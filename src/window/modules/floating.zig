//! Floating drag/resize and tiled edge-split gestures.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const build_options = @import("build_options");
const types = @import("types");
const window = @import("window");
const registry = @import("registry");
const focus = @import("focus");
const query = @import("query");
const hz = @import("hz");
const pipeline = @import("pipeline");
const usable_area = @import("usable_area");
const reconcile_tails = @import("reconcile_tails");
const model = @import("model");
const scaling = @import("scaling");
const reconcile = @import("reconcile");
const port = @import("layout_port");
const layout = @import("layout_provider").provider;

const DragMode = enum { move, resize, tiled_split };

pub const ResizeCorner = enum { top_left, top_right, bottom_left, bottom_right };
pub const GrabEdge = port.SplitEdge;
pub const SplitKnob = port.SplitKnob;
pub const TiledSplit = port.SplitPlan;

const edge_band: i32 = 8;

pub fn grabEdge(x: i16, y: i16, rect: model.Rect) ?GrabEdge {
    const px: i32 = x;
    const py: i32 = y;
    const x0: i32 = rect.x;
    const y0: i32 = rect.y;
    const x1: i32 = rect.x + @as(i32, rect.width);
    const y1: i32 = rect.y + @as(i32, rect.height);
    var best_dist: i32 = edge_band + 1;
    var best: ?GrabEdge = null;
    const cand = [_]struct { GrabEdge, i32 }{ .{ .left, @intCast(@abs(px - x0)) }, .{ .right, @intCast(@abs(px - x1)) }, .{ .top, @intCast(@abs(py - y0)) }, .{ .bottom, @intCast(@abs(py - y1)) } };
    for (cand) |c| {
        if (c[1] <= edge_band and c[1] < best_dist) {
            best_dist = c[1];
            best = c[0];
        }
    }
    return best;
}

pub fn mappedSplitDelta(split: TiledSplit, dx: i32, dy: i32) f32 {
    return switch (split.knob) {
        .primary => split.sign * (@as(f32, @floatFromInt(dx)) / split.wa_w),
        .balance => @as(f32, @floatFromInt(dy)) / split.wa_h,
    };
}

pub const WaEdges = struct { left: i32, right: i32, top: i32, bottom: i32 };

pub const DragState = struct {
    active: bool = false,
    window: core.WindowId = 0,
    mode: DragMode = .move,
    split: TiledSplit = .{},
    resize_corner: ResizeCorner = .bottom_right,
    start_x: i16 = 0,
    start_y: i16 = 0,
    start_win_x: i16 = 0,
    start_win_y: i16 = 0,
    start_win_width: u16 = 0,
    start_win_height: u16 = 0,
    snap_px: i32 = 0,
    workarea: WaEdges = .{ .left = 0, .right = 0, .top = 0, .bottom = 0 },
    last_commit_ns: u64 = 0,
    pending_rect: ?model.Rect = null,
    last_committed: ?model.Rect = null,
};

const max_resize_commit_hz: f64 = 60.0;

fn snapDistance() i32 {
    const cs = core.getState();
    const sv = cs.config.floating.snap_distance;
    if (sv.value == 0) return 0;
    const sw: f32 = @floatFromInt(cs.screen.width_in_pixels);
    return @intFromFloat(@round(scaling.scaleToPixels(sv, sw)));
}

fn workarea() WaEdges {
    const cs = core.getState();
    const bw2: i32 = @as(i32, core.borderWidth()) * 2;
    const work = usable_area.workArea(cs.screen);
    return .{ .left = work.x, .right = work.x + @as(i32, work.width) - bw2, .top = work.y, .bottom = work.y + @as(i32, work.height) - bw2 };
}

inline fn snapAxis(pos: i32, dim: i32, near: i32, far: i32, snap: i32) i32 {
    if (@abs(pos - near) < snap) return near;
    if (@abs((pos + dim) - far) < snap) return far - dim;
    return pos;
}

pub fn nearestResizeCorner(x: i16, y: i16, rect: model.Rect) ResizeCorner {
    const mid_x: i32 = rect.x + @divTrunc(@as(i32, rect.width), 2);
    const mid_y: i32 = rect.y + @divTrunc(@as(i32, rect.height), 2);
    const west: bool = @as(i32, x) < mid_x;
    const north: bool = @as(i32, y) < mid_y;
    if (west and north) return .top_left;
    if (!west and north) return .top_right;
    if (west and !north) return .bottom_left;
    return .bottom_right;
}

const State = struct { drag: DragState = .{}, pending_float: bool = false };
var floatingState: State = .{};

pub fn resetState() void {
    floatingState = .{};
}

pub fn resetForTests() void {
    resetState();
}

pub fn init() anyerror!void {
    resetState();
}

pub fn deinit() void {
    resetState();
}

/// Test-only hook to plant an active drag without an X press. Calling it from
/// production code is rejected at comptime.
pub fn seedLeakedDragForTest(win: model.WindowId) void {
    if (comptime !builtin.is_test) @compileError("floating.seedLeakedDragForTest is test-only");
    floatingState = .{ .drag = .{ .active = true, .window = win } };
}

pub fn startDrag(win: u32, button: u8, x: i16, y: i16) void {
    const cs = core.getState();
    if (floatingState.drag.active or usable_area.isSurfaceWindow(win) or model.isCovering(pipeline.state(), win)) return;
    if (pipeline.state().store.get(win) == null) return;
    const cur = reconcile.truthRect(pipeline.state(), win) orelse (window.getGeometry(cs.conn, win) orelse return);
    const resize_corner: ResizeCorner = if (button == 1) .bottom_right else nearestResizeCorner(x, y, cur);
    const split_plan: ?TiledSplit = if (query.isTiledMode(win)) blk: {
        const m = pipeline.state();
        const edge = grabEdge(x, y, cur) orelse break :blk null;
        break :blk layout.geometry.splitPlan(m, win, edge, cur, usable_area.workArea(cs.screen), primaryOnRight(), m.viewParamsConst().kind);
    } else null;
    const snap_px = snapDistance();
    const mode: DragMode = if (split_plan != null) .tiled_split else if (button == 1) .move else .resize;
    const wa: WaEdges = if (snap_px > 0) workarea() else .{ .left = 0, .right = 0, .top = 0, .bottom = 0 };
    floatingState = .{
        .drag = .{
            .active = true,
            .window = win,
            .mode = mode,
            .split = split_plan orelse .{},
            .resize_corner = resize_corner,
            .start_x = x,
            .start_y = y,
            .start_win_x = cur.x,
            .start_win_y = cur.y,
            .start_win_width = cur.width,
            .start_win_height = cur.height,
            .snap_px = snap_px,
            .workarea = wa,
        },
        .pending_float = split_plan == null and query.isTiledMode(win),
    };
    focus.grabFocus(win, .user_command);
    if (split_plan == null) {
        const s = pipeline.syncSink();
        s.stackOnly(win, .above);
        reconcile.floatRaise(win);
        s.flush();
    }
}

inline fn primaryOnRight() bool {
    if (comptime !build_options.has_tiling) return false;
    return core.getState().config.tiling.master_side == .right;
}

fn computeMoveRect(drag: DragState, dx: i32, dy: i32, wa: WaEdges, was_pending_float: bool) model.Rect {
    const snap = drag.snap_px;
    const raw_x: i32 = @as(i32, drag.start_win_x) + dx;
    const raw_y: i32 = @as(i32, drag.start_win_y) + @as(i32, dy);
    const win_w: i32 = drag.start_win_width;
    const win_h: i32 = drag.start_win_height;
    const mx: i16 = model.satI16(if (was_pending_float) raw_x else snapAxis(raw_x, win_w, wa.left, wa.right, snap));
    const my: i16 = model.satI16(if (was_pending_float) raw_y else snapAxis(raw_y, win_h, wa.top, wa.bottom, snap));
    return .{ .x = mx, .y = my, .width = drag.start_win_width, .height = drag.start_win_height };
}

pub const HintLimits = struct { min_w: i32, min_h: i32, max_w: i32, max_h: i32, hints: model.SizeHints };

fn sizeEnvelope(hints: model.SizeHints, bw2: i32, min_dim: i32) HintLimits {
    const unbounded: i32 = @as(i32, std.math.maxInt(u16));
    return .{
        .min_w = @max(min_dim, if (hints.min_width == 0) 0 else @as(i32, hints.min_width) + bw2),
        .min_h = @max(min_dim, if (hints.min_height == 0) 0 else @as(i32, hints.min_height) + bw2),
        .max_w = if (hints.max_width == 0) unbounded else @as(i32, hints.max_width) + bw2,
        .max_h = if (hints.max_height == 0) unbounded else @as(i32, hints.max_height) + bw2,
        .hints = hints,
    };
}

fn clampOuter(v: u16, min: i32, max: i32) u16 {
    return @intCast(std.math.clamp(@as(i32, v), min, @max(min, max)));
}

fn sizeHintLimits(win: u32) HintLimits {
    const bw2: i32 = @as(i32, core.borderWidth()) * 2;
    const min_dim: i32 = if (comptime build_options.has_tiling) core.getState().config.tiling.min_window_dim else types.default_min_window_dim;
    const hints: model.SizeHints = if (pipeline.state().store.get(win)) |e| e.size_hints else .{};
    return sizeEnvelope(hints, bw2, min_dim);
}

pub fn computeResizeRect(drag: DragState, dx: i32, dy: i32, wa: WaEdges, limits: HintLimits, break_aspect: bool) model.Rect {
    const snap = drag.snap_px;
    const left = drag.resize_corner == .top_left or drag.resize_corner == .bottom_left;
    const top = drag.resize_corner == .top_left or drag.resize_corner == .top_right;
    const start_x: i32 = drag.start_win_x;
    const start_y: i32 = drag.start_win_y;
    const start_w: i32 = drag.start_win_width;
    const start_h: i32 = drag.start_win_height;
    const anchor_x: i32 = start_x + (if (left) start_w else 0);
    const anchor_y: i32 = start_y + (if (top) start_h else 0);
    const moving_x: i32 = snapAxis(start_x + (if (left) 0 else start_w) + dx, 0, wa.left, wa.right, snap);
    const moving_y: i32 = snapAxis(start_y + (if (top) 0 else start_h) + dy, 0, wa.top, wa.bottom, snap);
    const new_left: i32 = @min(anchor_x, moving_x);
    const new_right: i32 = @max(anchor_x, moving_x);
    const new_top: i32 = @min(anchor_y, moving_y);
    const new_bottom: i32 = @max(anchor_y, moving_y);
    var clamped_w: i32 = std.math.clamp(new_right - new_left, limits.min_w, @max(limits.min_w, limits.max_w));
    var clamped_h: i32 = std.math.clamp(new_bottom - new_top, limits.min_h, @max(limits.min_h, limits.max_h));
    if (!break_aspect) {
        const fit = limits.hints.aspectFit(@intCast(clamped_w), @intCast(clamped_h));
        clamped_w = fit.width;
        clamped_h = fit.height;
    }
    const pinned_x: i32 = if (moving_x < anchor_x) anchor_x - clamped_w else new_left;
    const pinned_y: i32 = if (moving_y < anchor_y) anchor_y - clamped_h else new_top;
    return .{ .x = model.satI16(pinned_x), .y = model.satI16(pinned_y), .width = @intCast(clamped_w), .height = @intCast(clamped_h) };
}

fn detachToFloating(win: core.WindowId) bool {
    const m = pipeline.mut();
    const e = m.store.getPtr(win) orelse return false;
    if (model.isCovering(m, win) or e.anchor != .tiled) return false;
    const r = reconcile.lastRectFor(win) orelse return false;
    model.detachTiledToFloating(m, e, win, r);
    pipeline.reconcileGrab(.{});
    return true;
}

fn dragRect(win: core.WindowId, r: model.Rect) void {
    const m = pipeline.mut();
    setFloatingRect(m, win, r);
    reconcile.reconcileDragTick(m, pipeline.syncSink(), win);
}

fn commitPeriodNs(rate: f64) u64 {
    const min_period_ns: u64 = 1_000_000_000 / 1000;
    if (rate <= 0.0) return min_period_ns;
    return @max(@as(u64, @intFromFloat(@ceil(@as(f64, 1_000_000_000.0) / rate))), min_period_ns);
}

fn rectChanged(drag: *const DragState, r: model.Rect) bool {
    const last = drag.last_committed orelse return true;
    return !std.meta.eql(last, r);
}

fn commitTiledSplit(drag: *DragState, dx: i32, dy: i32) void {
    const s = drag.split;
    const rate: f64 = @min(hz.detectedHz(), max_resize_commit_hz);
    const now = core.monotonicNs();
    if (now - drag.last_commit_ns < commitPeriodNs(rate)) return;
    drag.last_commit_ns = now;
    const m = pipeline.state();
    const p = m.viewParamsConst().*;
    const desired = s.start + mappedSplitDelta(s, dx, dy);
    const live: f32 = switch (s.knob) {
        .primary => p.primary_width,
        .balance => p.secondary_balance,
    };
    const delta = desired - live;
    if (delta == 0) return;
    switch (s.knob) {
        .primary => window.adjustPrimaryWidthAction(delta),
        .balance => window.adjustSecondaryBalance(delta),
    }
}

pub fn updateDrag(x: i16, y: i16, break_aspect: bool) void {
    if (!floatingState.drag.active) return;
    const drag = &floatingState.drag;
    const was_pending_float = floatingState.pending_float;
    if (floatingState.pending_float) {
        floatingState.pending_float = false;
        if (!detachToFloating(drag.window)) {
            drag.active = false;
            return;
        }
    }
    const dx: i32 = @as(i32, x) - @as(i32, drag.start_x);
    const dy: i32 = @as(i32, y) - @as(i32, drag.start_y);
    const wa = drag.workarea;
    const step: struct { rect: model.Rect, rate: f64 } = switch (drag.mode) {
        .move => .{
            .rect = computeMoveRect(drag.*, dx, dy, wa, was_pending_float),
            .rate = hz.detectedHz(),
        },
        .resize => .{
            .rect = computeResizeRect(drag.*, dx, dy, wa, sizeHintLimits(drag.window), break_aspect),
            .rate = @min(hz.detectedHz(), max_resize_commit_hz),
        },
        .tiled_split => {
            commitTiledSplit(drag, dx, dy);
            return;
        },
    };
    drag.pending_rect = step.rect;
    const rate = step.rate;
    const now = core.monotonicNs();
    if (now - drag.last_commit_ns >= commitPeriodNs(rate)) {
        if (rectChanged(drag, step.rect)) {
            drag.last_commit_ns = now;
            drag.last_committed = step.rect;
            dragRect(drag.window, step.rect);
        }
        drag.pending_rect = null;
    }
}

pub fn stopDrag() void {
    if (floatingState.drag.active) {
        const drag = &floatingState.drag;
        if (drag.pending_rect) |r| {
            if (rectChanged(drag, r)) dragRect(drag.window, r);
            drag.pending_rect = null;
        }
    }
    floatingState = .{};
}

pub fn cancelDragForWindow(win: u32) void {
    if (floatingState.drag.active and floatingState.drag.window == win) floatingState = .{};
}

pub fn isDragging() bool {
    return floatingState.drag.active;
}

pub fn isResizingWindow(win: u32) bool {
    return floatingState.drag.active and floatingState.drag.mode == .resize and floatingState.drag.window == win;
}

pub fn setFloatingRect(m: *model.Model, win: model.WindowId, r: model.Rect) void {
    const e = m.store.getPtr(win) orelse return;
    if (e.presence == .covering) return;
    if (e.anchor == .floating) e.anchor.floating = r;
}

pub fn honorConfigureRequest(m: *model.Model, win: model.WindowId, req: model.ConfigureReq) model.HonorDecision {
    if (registry.callHookBool(.isWindowHidden, .{ m, win })) return .ignored;
    const e = m.store.getPtr(win) orelse return .ignored;
    if (e.presence == .covering) return .ignored;
    switch (e.anchor) {
        .floating => |*r| {
            if (req.x) |v| r.x = v;
            if (req.y) |v| r.y = v;
            const bw2: i32 = if (core.isReady()) @as(i32, core.borderWidth()) * 2 else 0;
            const min_dim: i32 = if (!core.isReady()) 0 else if (comptime build_options.has_tiling) core.getState().config.tiling.min_window_dim else types.default_min_window_dim;
            const limits = sizeEnvelope(e.size_hints, bw2, min_dim);
            if (req.width) |v| r.width = clampOuter(v, limits.min_w, limits.max_w);
            if (req.height) |v| r.height = clampOuter(v, limits.min_h, limits.max_h);
            if (req.width != null or req.height != null) {
                const fit = e.size_hints.aspectFit(r.width, r.height);
                r.width = fit.width;
                r.height = fit.height;
            }
            return .geometry_applied;
        },
        .tiled => return if (req.border_width != null) .border_only else .ignored,
    }
}

pub fn toggleFloating(win: model.WindowId) void {
    const m = pipeline.mut();
    const e = m.store.getPtr(win) orelse return;
    if (model.isCovering(m, win)) return;
    switch (e.anchor) {
        .tiled => {
            const r = reconcile.lastRectFor(win) orelse return;
            model.detachTiledToFloating(m, e, win, r);
        },
        .floating => |r| {
            e.anchor = .tiled;
            if (!repairStrandedHome(m, e, win)) {
                e.anchor = .{ .floating = r };
                return;
            }
        },
    }
    reconcile_tails.retile(.{ .mode = .restack }, null);
}

fn repairStrandedHome(m: *model.Model, e: *model.Entry, win: model.WindowId) bool {
    if (model.findHome(m, win) != null) return true;
    const dest = model.preferredSeat(e.*, m.current) orelse return false;
    return m.ws[dest.index].tiled_order.append(win);
}

pub const module: @import("window.contract").WindowModule = .{
    .name = "floating",
    .init = init,
    .deinit = deinit,
    .resetForTests = resetForTests,
    .startDrag = startDrag,
    .stopDrag = stopDrag,
    .updateDrag = updateDrag,
    .isDragging = isDragging,
    .isResizingWindow = isResizingWindow,
    .cancelDragForWindow = cancelDragForWindow,
    .setFloatingRect = setFloatingRect,
    .honorConfigureRequest = honorConfigureRequest,
    .toggleFloatingWindow = toggleFloating,
};
