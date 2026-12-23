//! Draw submission, paint pass, and scoped repaints: full/blocking draws, center-row layout, damage tracking, and click-bound recording.

const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const drawing = @import("drawing");
const focus = @import("focus");
const log = std.log.scoped(.render);
const pipeline = @import("pipeline");
const model = @import("model");
const reconcile = @import("reconcile");
const query = @import("query");
const bar_config = @import("bar.config");
const contract = @import("bar.contract");
const segmod = @import("segment");
const title_cache = @import("title_cache");
const window = @import("window");
const state = @import("state");

const center_slot_ids = segmod.center_slot_ids;
const self_ticking_ids = segmod.self_ticking_ids;
const State = state.State;
const SegBound = state.SegBound;
const max_click_bounds = state.max_click_bounds;

// Center-row layout math

// Center-row layout math

// Divide leftover width across center slots; earlier slots take the remainder
// so rounding never loses pixels.
pub fn centerShare(remaining: u16, count: u16, idx: u16) u16 {
    const base = @divFloor(remaining, count);
    const extra: u16 = @intCast(@rem(remaining, count));
    return if (idx < extra) base + 1 else base;
}

/// Width left for center slots after fixed-width left segments claim their
/// natural widths and spacing. Center slots themselves are not measured here.
pub fn centerRowBudget(lay: bar_config.BarLayout, avail: u16, scaled_spacing: u16, frame: *const segmod.Frame, clock_width: u16) struct { remaining: u16, center_count: u16 } {
    var remaining: u16 = 0;
    var center_count: u16 = 0;
    if (lay.position != .center) return .{ .remaining = remaining, .center_count = center_count };
    const clamped = @min(@max(segmod.title_min_width, avail -| scaled_spacing), avail);
    var claim: u16 = 0;
    for (lay.segments.items) |s| {
        const id = segmod.segId(s);
        if (segmod.isRole(id, center_slot_ids)) {
            center_count += 1;
            continue;
        }
        claim +|= segmod.naturalWidthOf(id, frame, clock_width);
        claim +|= scaled_spacing;
    }
    remaining = clamped -| claim;
    return .{ .remaining = remaining, .center_count = center_count };
}

pub fn mergedClockWidth(ctx: anytype, config: *const bar_config.Config, height: u16, measure: *const fn (@TypeOf(ctx), []const u8, bar_config.SegmentProps) u16) u16 {
    var width: u16 = 0;
    if (comptime self_ticking_ids.len == 0) return width;
    for (self_ticking_ids) |cid| {
        if (segmod.segmentAt(cid).measureString) |measureStringHook|
            width = @max(width, measure(ctx, measureStringHook(), config.segmentProps(segmod.segmentAt(cid).name)) +|
                config.scaledSegmentPadding(height) *| 2);
    }
    return width;
}

// Live-state collection into frame scratch. Window ids are snapshotted once
// per full draw; titles and geometry stay lazy until the row is painted.

const collect_hidden_set = window.providerOf(.collectHiddenSet);

pub fn fillDrawCtx(s: *State, ctx: *segmod.DrawCtx) void {
    ctx.frame = s.frame.frame;
    ctx.frame.workspace_has_windows = s.frame.ws_has_windows[0..s.frame.frame.workspace_count];
    var minimized_api: segmod.MinimizedApi = .{};
    if (collect_hidden_set != null)
        minimized_api.collect = minimizedCollect;
    ctx.minimized_api = minimized_api;
    const entries = s.frame.entries[0..s.frame.entries_len];
    for (entries) |*e| {
        e.title = title_cache.peekTitle(e.window);
        e.geom = titleGeom(e.window, s.title_data.minimized.contains(e.window));
    }
    ctx.focused_window = focus.getFocused();
    ctx.current_ws_entries = entries;
    ctx.minimized_set = &s.title_data.minimized;
}

pub fn scanLiveFrame(s: *State) void {
    const m = pipeline.state();
    if (build_options.has_minimize) {
        if (s.title_data.minimized_api.collect) |f| f(m, &s.title_data.minimized, s.render.allocator);
    }
    if (build_options.has_workspaces) {
        s.frame.frame.workspace_count = @intCast(query.getWorkspaceCount());
        s.frame.frame.current_workspace = @intCast(m.current.index);
        s.frame.frame.is_all_view_active = m.all_view_active;
        @memset(&s.frame.ws_has_windows, false);
        s.frame.entries_len = 0;
        const cur_ws: model.WSId = model.WSId.fromIndex(s.frame.frame.current_workspace);
        const cur_bit: u64 = if (s.frame.frame.current_workspace < s.frame.frame.workspace_count)
            model.bit(cur_ws)
        else
            0;
        // Single pass accumulates masks and titled entries: current workspace
        // (including minimized) plus all-view visible foreign windows.
        var combined_mask: u64 = 0;
        for (query.allWindowsInto(&s.snapshot)) |entry| {
            combined_mask |= entry.mask;
            const on_current = cur_bit != 0 and model.maskedOn(entry.mask, cur_ws);
            const all_view_shown = m.all_view_active and entry.presence != .parked;
            if ((on_current or all_view_shown) and s.frame.entries_len < state.max_frame_windows) {
                s.frame.entries[s.frame.entries_len] = .{ .window = entry.win, .title = "", .geom = segmod.offscreen_rect };
                s.frame.entries_len += 1;
            }
        }
        for (0..s.frame.frame.workspace_count) |i| s.frame.ws_has_windows[i] = model.maskedOn(combined_mask, model.WSId.fromIndex(i));
    }
}

fn titleGeom(win: u32, minimized: bool) model.Rect {
    if (minimized) return segmod.offscreen_rect;
    return reconcile.truthRect(pipeline.state(), win) orelse segmod.offscreen_rect;
}

fn minimizedCollect(m: *const anyopaque, set: *std.AutoHashMapUnmanaged(u32, void), allocator: std.mem.Allocator) void {
    const mm: *const model.Model = @ptrCast(@alignCast(m));
    if (collect_hidden_set) |mod|
        mod.collectHiddenSet.?(mm, set, allocator);
}

// State operations: damage bookkeeping, click bounds, clock scope/measurement.

inline fn segDirty(self: *const State, id: ?usize) bool {
    const i = id orelse return false;
    if (comptime !segmod.hasRegisteredSegments()) return false;
    return self.dirty.segments[i];
}

fn selfTickerIndex(id: ?usize) ?usize {
    return segmod.roleIndexOf(id, self_ticking_ids);
}

pub fn markDirty(self: *State) void {
    self.dirty.flag = true;
    @memset(&self.dirty.segments, true);
}

pub fn clearSegmentDirty(self: *State, id: ?usize) void {
    const i = id orelse return;
    if (comptime !segmod.hasRegisteredSegments()) return;
    self.dirty.segments[i] = false;
}

/// Union a painted horizontal span into the blit region. Width is clamped to
/// u16 so a long row cannot wrap the blit bounds.
pub inline fn extendDirtySpan(self: *State, x: u16, w: u16) void {
    if (w == 0) return;
    const x32: u32 = x;
    const w32: u32 = w;
    if (self.dirty.span_w == 0) {
        self.dirty.span_x = x;
        self.dirty.span_w = w;
    } else {
        const old_end: u32 = @as(u32, self.dirty.span_x) + self.dirty.span_w;
        const new_end: u32 = x32 + w32;
        const union_start = @min(x32, @as(u32, self.dirty.span_x));
        const union_end = @max(new_end, old_end);
        self.dirty.span_x = @intCast(union_start);
        self.dirty.span_w = @intCast(@min(union_end - union_start, std.math.maxInt(u16)));
    }
}

pub fn clearRegion(self: *State, x: u16, w: u16) void {
    self.render.dc.fillRect(x, 0, w, self.render.height, state.renderBar().bg);
    extendDirtySpan(self, x, w);
}

fn resetDirtySpan(s: *State) void {
    s.dirty.span_x = 0;
    s.dirty.span_w = 0;
}

fn queueDirtyBlit(s: *State) void {
    if (s.dirty.span_w > 0)
        s.render.dc.queueBlit(s.dirty.span_x, s.dirty.span_w);
}

pub fn markDirtySource(self: *State, source: segmod.DirtySourcesSource) void {
    self.dirty.flag = true;
    for (segmod.all(), 0..) |m, i| {
        if (segmod.hasSource(m.dirty_sources, source)) self.dirty.segments[i] = true;
    }
}

pub fn isSegmentRepaintable(self: *const State, id: ?usize) bool {
    const i = id orelse return false;
    if (segDirty(self, id)) return true;
    if (segmod.segmentAt(i).needsRepaint) |q| return q();
    return false;
}

pub fn isFullDirty(self: *const State) bool {
    for (self.dirty.segments) |d| {
        if (!d) return false;
    }
    return true;
}

pub fn pendingFullRedraw(self: *const State) bool {
    return self.dirty.flag and isFullDirty(self);
}

inline fn anyLayoutSegment(self: *const State, comptime pred: anytype) bool {
    for (state.renderBar().layout.items) |lay| {
        for (lay.segments.items) |seg| {
            if (pred(self, segmod.segId(seg))) return true;
        }
    }
    return false;
}

pub fn hasPendingRepaintWork(self: *const State) bool {
    return anyLayoutSegment(self, isSegmentRepaintable);
}

pub fn hasLayoutSegmentDirty(self: *const State) bool {
    return anyLayoutSegment(self, segDirty);
}

/// Remember clickable segment bounds for the current layout generation.
/// Bounds are capped; overflow simply stops recording new hit regions.
pub fn recordClickBound(self: *State, id: ?usize, x: u16, w: u16) void {
    const i = id orelse return;
    if (!segmod.segmentAt(i).clickable) return;
    if (self.clicks.len >= max_click_bounds) return;
    self.clicks.bounds[self.clicks.len] = .{ .id = i, .x = x, .w = w, .gen = self.layout_gen };
    self.clicks.len += 1;
}

pub fn recordedBound(self: *const State, id: usize) ?SegBound {
    for (self.clicks.bounds[0..self.clicks.len]) |b| {
        if (b.id == id) return b;
    }
    return null;
}

fn widthChanged(self: *const State, id: ?usize, w: u16) bool {
    const i = id orelse return false;
    const b = recordedBound(self, i) orelse return false;
    return b.w != w;
}

pub fn measureSegmentWidth(self: *State, frame: *const segmod.Frame, id: ?usize) u16 {
    return segmod.naturalWidthOf(id, frame, self.clock.width);
}

pub fn recordSelfTickerScope(self: *State, id: ?usize, x: u16, w: u16) void {
    if (comptime self_ticking_ids.len == 0) return;
    if (selfTickerIndex(id)) |i| {
        self.clock.segs[i] = .{ .x = x, .width = w, .valid = true, .gen = self.layout_gen };
    }
}

pub fn adoptFreshClockWidth(self: *State) bool {
    const fresh = mergedClockWidth(self.render.dc, state.renderBar(), self.render.height, drawing.DrawContext.measureTextWidthStyled);
    if (fresh == self.clock.width) return false;
    self.clock.width = fresh;
    return true;
}

/// Redraw only self-ticking clock slots in place; the cached scope must match
/// the current layout generation because a row re-solve invalidates positions.
pub fn drawClockOnly(s: *State) void {
    if (comptime self_ticking_ids.len == 0) return;
    for (self_ticking_ids, 0..) |cid, i| {
        const sc = s.clock.segs[i];
        if (!sc.valid) continue;
        std.debug.assert(sc.gen == s.layout_gen);
        redrawSlotScoped(s, cid, sc.x, sc.width, null, true);
    }
}

// Draw submission

fn frameCtx(s: *State) segmod.DrawCtx {
    return .{ .dc = s.render.dc, .config = state.renderBar(), .height = s.render.height, .conn = s.win.conn, .allocator = s.render.allocator, .frame = .{} };
}

pub fn refreshCompositorIfDue(s: *State) void {
    if (s.render.dc.maybeRefreshCompositor()) markDirty(s);
}

pub fn performDraw() void {
    const s = state.gBar.state orelse return;
    if (!s.vis.shown) return;
    refreshCompositorIfDue(s);
    if (!s.dirty.flag) _ = foldModuleRedraw(s);
    if (!s.dirty.flag and !hasPendingRepaintWork(s)) return;
    // Animated-only wake: frame facts unchanged, reuse last_ctx.
    if (!s.dirty.flag and s.frame.ctx_valid and !hasLayoutSegmentDirty(s)) {
        drawAllInner(s, &s.frame.last_ctx);
        queueDirtyBlit(s);
        return;
    }
    scanLiveFrame(s);

    var ctx = frameCtx(s);
    fillDrawCtx(s, &ctx);
    drawAllInner(s, &ctx);
    if (ctx.minimized_api.collect != null) s.title_data.minimized_api = ctx.minimized_api;
    s.frame.last_ctx = ctx;
    s.frame.ctx_valid = true;
    queueDirtyBlit(s);
    s.dirty.flag = false;
}

pub fn submitDrawBlockingFull() void {
    const s = state.gBar.state orelse return;
    markDirty(s);
    performDraw();
}

pub fn blitWindow() void {
    const s = state.gBar.state orelse return;
    if (!s.vis.shown) return;
    s.render.dc.queueBlit(0, s.render.width);
}

/// Request a full redraw from any callback without borrowing render state;
/// the next paint pass picks up the dirty flag.
pub fn requestFullRedraw() void {
    if (state.gBar.state) |s| markDirty(s);
}

const RedrawFold = struct {
    s: *State,
    width_changed: bool = false,

    fn onPending(self: *@This(), i: usize) void {
        const cur = measureSegmentWidth(self.s, &self.s.frame.frame, @as(?usize, i));
        if (recordedBound(self.s, i)) |rec| {
            if (rec.w == cur) {
                self.s.dirty.segments[i] = true;
                return;
            }
        }
        self.width_changed = true;
    }
};

pub fn foldModuleRedraw(s: *State) bool {
    if (comptime !segmod.hasRegisteredSegments()) return false;
    const probes = comptime blk: {
        var list: [segmod.all().len]?*const fn () bool = undefined;
        for (segmod.all(), 0..) |seg, i| list[i] = seg.consumeRedrawRequest;
        break :blk list;
    };
    var fold: RedrawFold = .{ .s = s };
    if (!segmod.foldProbes(&fold, &probes, RedrawFold.onPending)) return false;
    s.dirty.flag = true;
    if (fold.width_changed) @memset(&s.dirty.segments, true);
    return true;
}

pub fn redrawInsideGrab() void {
    const s = state.gBar.state orelse return;
    if (!s.vis.shown) return;
    if (pendingFullRedraw(s)) return;
    performDraw();
}

fn redrawSegmentScoped(s: *State, id: usize) void {
    if (!s.vis.shown) return;
    if (pendingFullRedraw(s)) return;
    const tb = recordedBound(s, id) orelse return;
    std.debug.assert(tb.gen == s.layout_gen);
    redrawSlotScoped(s, id, tb.x, tb.w, tb.w, false);
}

fn redrawSlotScoped(s: *State, id: usize, x: u16, bound_w: u16, pinned_w: ?u16, flush_blit: bool) void {
    if (segmod.segmentAt(id).draw == null) return;
    clearRegion(s, x, bound_w);
    var ctx = frameCtx(s);
    const drawn = drawSegment(s, &ctx, id, x, pinned_w);
    // Failed draw stays dirty; successful zero-width paint clears the bit.
    if (!drawn.ok) return;
    clearSegmentDirty(s, id);
    if (!drawn.drew) return;
    const blit_w = @max(bound_w, drawn.painted.width);
    if (flush_blit) s.render.dc.blitRegion(x, blit_w) else s.render.dc.queueBlit(x, blit_w);
}

/// Repaint only the segment currently under a scroll or drag gesture, using
/// its recorded bound as the clip so neighbors are not disturbed.
pub fn redrawScopedSegment() void {
    const s = state.gBar.state orelse return;
    const id = s.scroll_segment orelse s.drag_segment orelse return;
    redrawSegmentScoped(s, id);
}

// Row geometry and the paint pass

const max_right_segments: usize = 16;
const max_row_slots: usize = 64;

/// Right-anchored layouts are measured left-to-right for budgeting, then laid
/// out right-to-left at paint time so their outer edge stays flush with the bar.
const RightCluster = struct { widths: [max_right_segments]u16 = undefined, count: usize = 0, ridx: usize = 0, total_raw: u32 = 0, scaled_spacing: u16 = 0, right_x: u16 = 0 };

pub const RowSlot = struct { id: ?usize = null, w: u16, x: u16 = 0, omit_gap: bool = false, center_idx: u16 = 0, repaintable: bool = false, self_ticking: bool = false, is_right: bool = false, right_layout_start: bool = false };

pub const RowPlan = struct {
    slots: [max_row_slots]RowSlot = undefined,
    len: usize = 0,
    right_total: u16 = 0,
    right_x: u16 = 0,
    cluster: RightCluster = .{},
    overflowed: bool = false,
    reflow: bool = false,

    inline fn push(self: *RowPlan, slot: RowSlot) void {
        if (self.len >= max_row_slots) {
            if (!self.overflowed) {
                self.overflowed = true;
                log.warn("Best-effort op failed (bar solveRowPlan): {}", .{error.RowPlanOverflow});
            }
            return;
        }
        self.slots[self.len] = slot;
        self.len += 1;
    }
};

const Drawn = struct { painted: contract.Painted, drew: bool, ok: bool };

inline fn reportDrewNothing(x: u16, s: *State, id: ?usize) contract.Painted {
    if (s.drawFailLogDue(id, core.realtimeMs()))
        log.warn("Best-effort op failed (bar drawSegment): {}", .{error.DrewInvalidSegment});
    return contract.Painted.nothing(x);
}

/// Draw one segment and translate its painted span into row bookkeeping.
/// A draw error is best-effort: log at a throttled rate, leave the segment
/// dirty, and let a later full draw retry it.
fn drawSegment(s: *State, ctx: *segmod.DrawCtx, id: ?usize, x: u16, width: ?u16) Drawn {
    const i = id orelse return .{ .painted = reportDrewNothing(x, s, null), .drew = false, .ok = false };
    const seg = segmod.segmentAt(i);
    if (seg.draw == null) return .{ .painted = reportDrewNothing(x, s, id), .drew = false, .ok = false };
    ctx.name = seg.name;
    ctx.width = width orelse measureSegmentWidth(s, &ctx.frame, id);
    const painted = seg.draw.?(@ptrCast(ctx), x) catch |e| {
        if (s.drawFailLogDue(id, core.realtimeMs()))
            log.warn("Best-effort op failed (bar drawSegment): {}", .{e});
        return .{ .painted = contract.Painted.nothing(x), .drew = false, .ok = false };
    };
    return .{ .painted = painted, .drew = segmod.finishDraw(seg, painted), .ok = true };
}

const RowAdvance = struct { end_x: u16, drawn: Drawn };

fn drawRowSegment(s: *State, ctx: *segmod.DrawCtx, id: ?usize, x: u16, w: u16, omit_gap: bool, scaled_spacing: u16) RowAdvance {
    const drawn = drawSegment(s, ctx, id, x, w);
    const end_x = if (drawn.drew) drawn.painted.end_x else x + w;
    if (omit_gap) return .{ .end_x = end_x, .drawn = drawn };
    clearRegion(s, end_x, scaled_spacing);
    return .{ .end_x = end_x + scaled_spacing, .drawn = drawn };
}

fn drawAllInner(s: *State, ctx: *segmod.DrawCtx) void {
    const r = &s.render;
    var is_full_redraw = isFullDirty(s);
    resetDirtySpan(s);

    if (is_full_redraw) clearRegion(s, 0, r.width);

    var plan: RowPlan = .{ .right_x = r.width };
    solveRowPlan(s, ctx, &plan);
    // Width reflow shifts downstream pixels: escalate to a full redraw/re-solve.
    if (!is_full_redraw and plan.reflow) {
        markDirty(s);
        is_full_redraw = true;
        clearRegion(s, 0, r.width);
        plan = .{ .right_x = r.width };
        solveRowPlan(s, ctx, &plan);
    }
    paintRowPlan(s, ctx, &plan, is_full_redraw);
}

/// Resolve every layout row into painted slot positions. Left/center rows are
/// budgeted with the measured right cluster width held back; right rows are
/// then placed right-to-left from the bar edge.
pub fn solveRowPlan(s: *State, ctx: *segmod.DrawCtx, plan: *RowPlan) void {
    s.layout_gen +%= 1;
    const r = &s.render;
    const fr = &ctx.frame;
    const bar = state.renderBar();
    const scaled_spacing = bar.scaledSpacing(r.height);
    plan.cluster.scaled_spacing = scaled_spacing;
    plan.cluster.right_x = r.width;

    // Measure right cluster once for left/center budgeting and draw reuse.
    for (bar.layout.items) |lay| {
        if (lay.position != .right) continue;
        for (lay.segments.items) |seg| {
            const w = measureSegmentWidth(s, fr, segmod.segId(seg));
            if (plan.cluster.count < max_right_segments) plan.cluster.widths[plan.cluster.count] = w;
            plan.cluster.count += 1;
            // u32: widths + gaps can exceed u16 on a very wide desktop.
            plan.cluster.total_raw += @as(u32, w) + scaled_spacing;
        }
        if (lay.segments.items.len > 0) plan.cluster.total_raw -= scaled_spacing;
    }
    plan.right_total = @intCast(@min(plan.cluster.total_raw, std.math.maxInt(u16)));

    var claimed: u16 = 0;
    for (bar.layout.items) |lay| {
        switch (lay.position) {
            .left, .center => {
                const avail = r.width -| claimed -| plan.right_total;
                const budget = centerRowBudget(lay, avail, scaled_spacing, fr, s.clock.width);
                const remaining = budget.remaining;
                const center_count = budget.center_count;
                var center_idx: u16 = 0;
                for (lay.segments.items) |seg| {
                    const id = segmod.segId(seg);
                    const is_center = (lay.position == .center) and segmod.isRole(id, center_slot_ids);
                    // Center slots split remaining budget evenly, no gap.
                    const w: u16 = if (is_center)
                        centerShare(remaining, center_count, center_idx)
                    else
                        measureSegmentWidth(s, fr, id);
                    if (widthChanged(s, id, w)) plan.reflow = true;
                    claimed = claimed +% w +% (if (is_center) 0 else scaled_spacing);
                    plan.push(.{ .id = id, .w = w, .omit_gap = is_center, .center_idx = center_idx, .repaintable = isSegmentRepaintable(s, id), .self_ticking = segmod.isRole(id, self_ticking_ids) });
                    if (is_center) center_idx += 1;
                }
            },
            .right => {
                const start = plan.cluster.ridx;
                plan.cluster.ridx += lay.segments.items.len;
                const widths: ?[]const u16 = if (plan.cluster.count > max_right_segments)
                    null
                else
                    plan.cluster.widths[start..][0..lay.segments.items.len];
                const n = lay.segments.items.len;
                var cur_x = plan.cluster.right_x;
                var pending_gap = false;
                var i = n;
                while (i > 0) {
                    i -= 1;
                    const id = segmod.segId(lay.segments.items[i]);
                    const seg_w = if (widths) |ws| ws[i] else measureSegmentWidth(s, fr, id);
                    if (widthChanged(s, id, seg_w)) plan.reflow = true;
                    cur_x = cur_x -| seg_w;
                    if (pending_gap) cur_x = cur_x -| scaled_spacing;
                    plan.push(.{ .id = id, .w = seg_w, .x = cur_x, .repaintable = isSegmentRepaintable(s, id), .self_ticking = segmod.isRole(id, self_ticking_ids), .is_right = true, .right_layout_start = i == n - 1 });
                    pending_gap = true;
                }
                plan.cluster.right_x = cur_x;
            },
        }
    }
}

/// Execute a solved row plan. Full redraws skip per-slot clearing; partial
/// redraws clear each repaintable slot plus the gap it owns, and only clear
/// the segment bit after a successful paint.
pub fn paintRowPlan(s: *State, ctx: *segmod.DrawCtx, plan: *const RowPlan, is_full_redraw: bool) void {
    const scaled_spacing = plan.cluster.scaled_spacing;
    var x: u16 = 0;
    var pending_gap = false;

    s.clicks.len = 0;
    for (plan.slots[0..plan.len]) |slot| {
        const slot_x = if (slot.is_right) slot.x else x;
        if (slot.self_ticking) recordSelfTickerScope(s, slot.id, slot_x, slot.w);
        recordClickBound(s, slot.id, slot_x, slot.w);

        if (!slot.repaintable) {
            if (!slot.is_right) {
                x += slot.w;
                if (!slot.omit_gap) x += scaled_spacing;
            } else {
                pending_gap = true;
            }
            continue;
        }

        if (!is_full_redraw) {
            const clear_w = if (slot.is_right or slot.omit_gap) slot.w else slot.w +| scaled_spacing;
            clearRegion(s, slot_x, clear_w);
        }

        if (slot.is_right) {
            if (slot.right_layout_start) pending_gap = false;
            const drawn = drawSegment(s, ctx, slot.id, slot.x, slot.w);
            if (drawn.drew and pending_gap) clearRegion(s, slot.x +| slot.w, scaled_spacing);
            pending_gap = true;
            if (drawn.ok) clearSegmentDirty(s, slot.id);
        } else {
            const x_before = x;
            const advance = drawRowSegment(s, ctx, slot.id, x, slot.w, slot.omit_gap, scaled_spacing);
            x = advance.end_x;
            extendDirtySpan(s, x_before, x - x_before);
            if (advance.drawn.ok) clearSegmentDirty(s, slot.id);
        }
    }
}
