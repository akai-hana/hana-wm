//! Draw submission, paint pass, and scoped repaints: full/blocking draws,
//! dirty tracking, clock tick, redraw-request fold, row solve/paint, and live
//! frame collection. Reads state through state.zig, never bar.zig.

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
const contract = @import("bar.contract");
const center_row = @import("center_row");
const segmod = @import("segment");
const title_cache = @import("title_cache");
const window = @import("window");
const state = @import("state");

const center_slot_ids = segmod.center_slot_ids;

const State = state.State;
const SegBound = state.SegBound;
const max_click_bounds = state.max_click_bounds;
const self_ticking_ids = segmod.self_ticking_ids;

// Live-state collection into frame scratch.

/// Hide-family provider resolved once at file scope.
const collect_hidden_set = window.hide.providerOf(.collectHiddenSet);

/// Fills the per-frame DrawCtx shared by segment draw hooks.
pub fn fillDrawCtx(s: *State, ctx: *segmod.DrawCtx) void {
    ctx.frame = s.frame.frame;
    ctx.frame.workspace_has_windows = s.frame.ws_has_windows[0..s.frame.frame.workspace_count];
    // Resolve minimized-state service up front so title need not name the addon.
    var minimized_api: segmod.MinimizedApi = .{};
    if (collect_hidden_set != null)
        minimized_api.collect = minimizedCollect;
    ctx.minimized_api = minimized_api;
    // Titles/geoms from caches (no X11 work).
    const entries = s.frame.entries[0..s.frame.entries_len];
    for (entries) |*e| {
        e.title = title_cache.peekTitle(e.window);
        e.geom = titleGeom(e.window, s.title_data.minimized.contains(e.window));
    }
    ctx.focused_window = focus.getFocused();
    ctx.current_ws_entries = entries;
    ctx.minimized_set = &s.title_data.minimized;
}

/// Reads workspace/window state into frame fields (pure model reads).
pub fn scanLiveFrame(s: *State) void {
    const m = pipeline.state();
    // Minimized set feeds the title snapshot.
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
        // Single pass accumulates masks and collects titled entries: current
        // workspace (including minimized) plus all-view visible foreign windows.
        var combined_mask: u64 = 0;
        for (query.allWindowsInto(&s.snapshot)) |entry| {
            combined_mask |= entry.mask;
            const on_current = cur_bit != 0 and model.maskedOn(entry.mask, cur_ws);
            const all_view_shown = m.all_view_active and entry.presence != .parked;
            if ((on_current or all_view_shown) and
                s.frame.entries_len < state.max_frame_windows)
            {
                // Id only: fillDrawCtx annotates title + geom before any
                // draw reads the entry.
                s.frame.entries[s.frame.entries_len] = .{
                    .window = entry.win,
                    .title = "",
                    .geom = segmod.offscreen_rect,
                };
                s.frame.entries_len += 1;
            }
        }
        for (0..s.frame.frame.workspace_count) |i| {
            s.frame.ws_has_windows[i] = model.maskedOn(combined_mask, model.WSId.fromIndex(i));
        }
    }
}

/// Title-slot geometry: offscreen while minimized or never placed, else truth
/// rect (no X round-trip).
fn titleGeom(win: u32, minimized: bool) model.Rect {
    if (minimized) return segmod.offscreen_rect;
    return reconcile.truthRect(pipeline.state(), win) orelse segmod.offscreen_rect;
}

/// Forwards hidden-set synthesis to the hide-family provider.
fn minimizedCollect(
    m: *const anyopaque,
    set: *std.AutoHashMapUnmanaged(u32, void),
    allocator: std.mem.Allocator,
) void {
    const mm: *const model.Model = @ptrCast(@alignCast(m));
    if (collect_hidden_set) |hooks|
        hooks.collectHiddenSet.?(mm, set, allocator);
}

// State operations: damage bookkeeping, click bounds, clock scope/measurement.

/// Dirty-bit read for a registry id (null id is never dirty).
inline fn segDirty(self: *const State, id: ?usize) bool {
    const i = id orelse return false;
    if (comptime !segmod.hasRegisteredSegments()) unreachable;
    return self.dirty.segments[i];
}

/// Index of `id` in self_ticking_ids, or null.
fn selfTickerIndex(id: ?usize) ?usize {
    return segmod.roleIndexOf(id, self_ticking_ids);
}

/// Flags a full redraw (dirty flag + every segment).
pub fn markDirty(self: *State) void {
    self.dirty.flag = true;
    @memset(&self.dirty.segments, true);
}

/// Clears the dirty bit for registry id `id` (null is a no-op).
pub fn clearSegmentDirty(self: *State, id: ?usize) void {
    const i = id orelse return;
    if (comptime !segmod.hasRegisteredSegments()) unreachable;
    self.dirty.segments[i] = false;
}

/// Extends the dirty span to cover [x, x + w).
pub inline fn extendDirtySpan(self: *State, x: u16, w: u16) void {
    if (w == 0) return;
    // Accumulate in u32, clamp back into u16 fields.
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

/// Clears a horizontal region to background and extends the dirty span.
pub fn clearRegion(self: *State, x: u16, w: u16) void {
    self.render.dc.fillRect(x, 0, w, self.render.height, state.renderBar().bg);
    extendDirtySpan(self, x, w);
}

fn resetDirtySpan(s: *State) void {
    s.dirty.span_x = 0;
    s.dirty.span_w = 0;
}

/// Enqueues the accumulated dirty span for blit, if anything changed.
fn queueDirtyBlit(s: *State) void {
    if (s.dirty.span_w > 0)
        s.render.dc.queueBlit(s.dirty.span_x, s.dirty.span_w);
}

/// Marks segments whose dirty_sources carry `source`, and flags bar dirty.
pub fn markDirtySource(self: *State, source: segmod.DirtySourcesSource) void {
    self.dirty.flag = true;
    for (segmod.all(), 0..) |m, i| {
        if (segmod.hasSource(m.dirty_sources, source)) self.dirty.segments[i] = true;
    }
}

/// True when the segment is dirty or its needsRepaint hook is active.
pub fn isSegmentRepaintable(self: *const State, id: ?usize) bool {
    const i = id orelse return false;
    if (segDirty(self, id)) return true;
    if (segmod.segmentAt(i).needsRepaint) |q| return q();
    return false;
}

/// True when every registry slot is dirty (full background clear trigger).
pub fn isFullDirty(self: *const State) bool {
    for (self.dirty.segments) |d| {
        if (!d) return false;
    }
    return true;
}

/// True when a full redraw (every segment) is pending.
pub fn pendingFullRedraw(self: *const State) bool {
    return self.dirty.flag and isFullDirty(self);
}

/// True when any layout segment matches `pred`.
inline fn anyLayoutSegment(self: *const State, comptime pred: anytype) bool {
    for (state.renderBar().layout.items) |lay| {
        for (lay.segments.items) |seg| {
            if (pred(self, segmod.segId(seg))) return true;
        }
    }
    return false;
}

/// True when any layout segment needs repaint work.
pub fn hasPendingRepaintWork(self: *const State) bool {
    return anyLayoutSegment(self, isSegmentRepaintable);
}

/// True when any layout segment has a dirty bit (frame facts changed).
pub fn hasLayoutSegmentDirty(self: *const State) bool {
    return anyLayoutSegment(self, segDirty);
}

/// Records on-screen bounds for click hit-testing.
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

/// True when newly solved width differs from the previous recorded bound.
fn widthChanged(self: *const State, id: ?usize, w: u16) bool {
    const i = id orelse return false;
    const b = recordedBound(self, i) orelse return false;
    return b.w != w;
}

/// Segment's natural width via its hook, or 0 for unknown/null id.
pub fn measureSegmentWidth(self: *State, frame: *const segmod.Frame, id: ?usize) u16 {
    return segmod.naturalWidthOf(id, frame, self.clock.width);
}

/// Records a self-ticker's layout bound for scoped clock repaints.
pub fn recordSelfTickerScope(self: *State, id: ?usize, x: u16, w: u16) void {
    // Guard zero-length Clock.segs in no-ticker builds.
    if (comptime self_ticking_ids.len == 0) return;
    if (selfTickerIndex(id)) |i| {
        // Use solved width rather than re-measuring.
        self.clock.segs[i] = .{
            .x = x,
            .width = w,
            .valid = true,
            .gen = self.layout_gen,
        };
    }
}

/// Re-derives merged clock width; returns whether it changed.
pub fn adoptFreshClockWidth(self: *State) bool {
    const fresh = center_row.mergedClockWidth(self.render.dc, state.renderBar(), self.render.height, drawing.DrawContext.measureTextWidthStyled);
    if (fresh == self.clock.width) return false;
    self.clock.width = fresh;
    return true;
}

/// Region-scope repaints every valid self-ticking segment.
pub fn drawClockOnly(s: *State) void {
    if (comptime self_ticking_ids.len == 0) return;
    for (self_ticking_ids, 0..) |cid, i| {
        const sc = s.clock.segs[i];
        if (!sc.valid) continue;
        // Scope must belong to the current layout generation.
        std.debug.assert(sc.gen == s.layout_gen);
        redrawSlotScoped(s, cid, sc.x, sc.width, null, true);
    }
}

// Draw submission

/// Per-frame DrawCtx skeleton; callers fill title slots via fillDrawCtx.
fn frameCtx(s: *State) segmod.DrawCtx {
    return .{
        .dc = s.render.dc,
        .config = state.renderBar(),
        .height = s.render.height,
        .conn = s.win.conn,
        .allocator = s.render.allocator,
        .frame = .{},
    };
}

/// Re-probes for a compositor started after map; marks dirty when it appears.
pub fn refreshCompositorIfDue(s: *State) void {
    if (s.render.dc.maybeRefreshCompositor()) markDirty(s);
}

/// Collects live state, paints into the off-screen pixmap, and queues one blit.
/// No flush here; caller flushes at batch end or ungrabAndFlush.
pub fn performDraw() void {
    const s = state.gBar.state orelse return;
    if (!s.vis.shown) return;
    // Turn a compositor-probe wake into a full repaint when needed.
    refreshCompositorIfDue(s);
    // Fold queued module redraw requests before checking repaint work.
    if (!s.dirty.flag) _ = foldModuleRedraw(s);
    // Skip full scan/measure when no repaint work is pending.
    if (!s.dirty.flag and !hasPendingRepaintWork(s)) return;
    // Animated-only wake (no dirty bits): frame facts unchanged, reuse last_ctx.
    if (!s.dirty.flag and s.frame.ctx_valid and
        !hasLayoutSegmentDirty(s))
    {
        // Reuse cached snapshot in place.
        drawAllInner(s, &s.frame.last_ctx);
        queueDirtyBlit(s);
        return;
    }
    scanLiveFrame(s);

    // Render inline from caches (no X11 round-trip).
    var ctx = frameCtx(s);
    fillDrawCtx(s, &ctx);
    drawAllInner(s, &ctx);
    // Cache minimized-state service; empty api leaves prior snapshot intact.
    if (ctx.minimized_api.collect != null) s.title_data.minimized_api = ctx.minimized_api;
    s.frame.last_ctx = ctx;
    s.frame.ctx_valid = true;
    // Enqueue dirty span only; no flush here.
    queueDirtyBlit(s);
    // Consume folded full-redraw flag; segment bits cleared while painting.
    s.dirty.flag = false;
}

pub fn submitDrawBlockingFull() void {
    const s = state.gBar.state orelse return;
    markDirty(s);
    performDraw();
}

/// Restores the whole window from the off-screen pixmap (Expose handling).
pub fn blitWindow() void {
    const s = state.gBar.state orelse return;
    if (!s.vis.shown) return;
    s.render.dc.queueBlit(0, s.render.width);
}

/// Requests a full repaint on the next draw.
pub fn requestFullRedraw() void {
    if (state.gBar.state) |s| markDirty(s);
}

/// Folds all queued module redraw requests into dirty state; true if any fired.
/// Unchanged-width requests mark just that segment; width changes or unrecorded
/// bounds escalate to a full repaint.
const RedrawFold = struct {
    s: *State,
    width_changed: bool = false,

    fn onPending(self: *@This(), i: usize) void {
        // Missing bound escalates so first paint is full.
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

/// Synchronous bar update safe inside xcb_grab_server (renders and queues blit;
/// caller's ungrabAndFlush ships one frame).
pub fn redrawInsideGrab() void {
    const s = state.gBar.state orelse return;
    if (!s.vis.shown) return;
    if (pendingFullRedraw(s)) return;
    performDraw();
}

/// Repaints only segment `id` at its recorded bound (queues blit, no flush).
fn redrawSegmentScoped(s: *State, id: usize) void {
    if (!s.vis.shown) return;
    if (pendingFullRedraw(s)) return;
    const tb = recordedBound(s, id) orelse return;
    // Bound must match current layout generation.
    std.debug.assert(tb.gen == s.layout_gen);
    redrawSlotScoped(s, id, tb.x, tb.w, tb.w, false);
}

/// Clears and repaints one slot, blitting max(reserved width, painted width).
/// `pinned_w` pins reserved width into ctx; `flush_blit` picks immediate flush.
fn redrawSlotScoped(s: *State, id: usize, x: u16, bound_w: u16, pinned_w: ?u16, flush_blit: bool) void {
    if (segmod.segmentAt(id).draw == null) return;
    // Clear the full reserved slot before repainting.
    clearRegion(s, x, bound_w);
    var ctx = frameCtx(s);
    // drawSegment catches/logs errors and reports painted width.
    const drawn = drawSegment(s, &ctx, id, x, pinned_w);
    // Failed draw stays dirty; successful zero-width paint clears the bit.
    if (!drawn.ok) return;
    clearSegmentDirty(s, id);
    if (!drawn.drew) return;
    const blit_w = @max(bound_w, drawn.painted.width);
    if (flush_blit) {
        s.render.dc.blitRegion(x, blit_w);
    } else {
        s.render.dc.queueBlit(x, blit_w);
    }
}

/// Repaints the active scroll target, else drag target.
pub fn redrawScopedSegment() void {
    const s = state.gBar.state orelse return;
    const id = s.scroll_segment orelse s.drag_segment orelse return;
    redrawSegmentScoped(s, id);
}

// Row geometry and the paint pass

/// Right-cluster scratch; overflow falls back to measure-at-draw.
const max_right_segments: usize = 16;

/// Fixed cap on solved row slots; overflow drops and logs once per frame.
const max_row_slots: usize = 64;

const RightCluster = struct {
    widths: [max_right_segments]u16 = undefined,
    count: usize = 0,
    ridx: usize = 0,
    total_raw: u32 = 0,
    scaled_spacing: u16 = 0,
    right_x: u16 = 0,
};

/// One solved row slot: geometry + paint flags.
pub const RowSlot = struct {
    /// Registry id resolved ONCE at push; null = unknown name, zero-width.
    id: ?usize = null,
    w: u16,
    /// Solved left edge (right cluster only; left/center paint threads cursor).
    x: u16 = 0,
    omit_gap: bool = false,
    center_idx: u16 = 0,
    repaintable: bool = false,
    self_ticking: bool = false,
    is_right: bool = false,
    /// First slot of its right layout (starts a fresh gap run).
    right_layout_start: bool = false,
};

/// Whole row's solved geometry in paint order (right cluster reversed).
pub const RowPlan = struct {
    slots: [max_row_slots]RowSlot = undefined,
    len: usize = 0,
    right_total: u16 = 0,
    right_x: u16 = 0,
    cluster: RightCluster = .{},
    overflowed: bool = false,
    /// A slot width changed from the previous bound; draw escalates to full.
    reflow: bool = false,

    /// Appends a solved slot; overflow drops and logs once per frame.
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

// Drawing

/// Draw result: `drew` vs `ok` differ for empty paints vs caught errors.
const Drawn = struct {
    painted: contract.Painted,
    drew: bool,
    ok: bool,
};

/// Warn (rate-limited) and report nothing painted for invalid segment.
inline fn reportDrewNothing(x: u16, s: *State, id: ?usize) contract.Painted {
    if (s.drawFailLogDue(id, core.realtimeMs()))
        log.warn("Best-effort op failed (bar drawSegment): {}", .{error.DrewInvalidSegment});
    return contract.Painted.nothing(x);
}

/// Draws a segment by registry dispatch and reports painted width via finishDraw.
fn drawSegment(s: *State, ctx: *segmod.DrawCtx, id: ?usize, x: u16, width: ?u16) Drawn {
    const i = id orelse return .{ .painted = reportDrewNothing(x, s, null), .drew = false, .ok = false };
    const seg = segmod.segmentAt(i);
    if (seg.draw == null) return .{ .painted = reportDrewNothing(x, s, id), .drew = false, .ok = false };
    // Pin name and width before drawing.
    ctx.name = seg.name;
    ctx.width = width orelse measureSegmentWidth(s, &ctx.frame, id);
    const painted = seg.draw.?(@ptrCast(ctx), x) catch |e| {
        // Rate-limited warning so a broken segment does not flood.
        if (s.drawFailLogDue(id, core.realtimeMs()))
            log.warn("Best-effort op failed (bar drawSegment): {}", .{e});
        // Caught error is a failure, not an empty zero-width paint.
        return .{ .painted = contract.Painted.nothing(x), .drew = false, .ok = false };
    };
    return .{
        .painted = painted,
        .drew = segmod.finishDraw(seg, painted),
        .ok = true,
    };
}

const RowAdvance = struct { end_x: u16, drawn: Drawn };

/// Draws one left-to-right segment, gap included unless `omit_gap`.
fn drawRowSegment(
    s: *State,
    ctx: *segmod.DrawCtx,
    id: ?usize,
    x: u16,
    w: u16,
    omit_gap: bool,
    scaled_spacing: u16,
) RowAdvance {
    const drawn = drawSegment(s, ctx, id, x, w);
    // Unpainted/errored segments still consume reserved width and gap.
    const end_x = if (drawn.drew) drawn.painted.end_x else x + w;
    if (omit_gap) return .{ .end_x = end_x, .drawn = drawn };
    clearRegion(s, end_x, scaled_spacing);
    return .{ .end_x = end_x + scaled_spacing, .drawn = drawn };
}

/// Solves row geometry then paints it; solve never draws, paint never measures.
fn drawAllInner(s: *State, ctx: *segmod.DrawCtx) void {
    const r = &s.render;
    var is_full_redraw = isFullDirty(s);
    resetDirtySpan(s);

    if (is_full_redraw) {
        clearRegion(s, 0, r.width);
    }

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

/// Measures the frame into `plan` (right cluster, then left/center); no paint bookkeeping.
pub fn solveRowPlan(s: *State, ctx: *segmod.DrawCtx, plan: *RowPlan) void {
    // New layout generation; paint stamps it for scoped-repaint asserts.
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
            if (plan.cluster.count < max_right_segments) {
                plan.cluster.widths[plan.cluster.count] = w;
            }
            plan.cluster.count += 1;
            // u32: widths + gaps can exceed u16 on a very wide desktop.
            plan.cluster.total_raw += @as(u32, w) + scaled_spacing;
        }
        if (lay.segments.items.len > 0) plan.cluster.total_raw -= scaled_spacing;
    }
    plan.right_total = @intCast(@min(plan.cluster.total_raw, std.math.maxInt(u16)));

    // Track claimed width for budgeting; paint threads its own cursor.
    var claimed: u16 = 0;
    for (bar.layout.items) |lay| {
        switch (lay.position) {
            .left, .center => {
                // Saturating: a pathological reservation clamps at 0, not wrap.
                const avail = r.width -| claimed -| plan.right_total;
                const budget = center_row.centerRowBudget(lay, avail, scaled_spacing, fr, s.clock.width);
                const remaining = budget.remaining;
                const center_count = budget.center_count;
                var center_idx: u16 = 0;
                for (lay.segments.items) |seg| {
                    const id = segmod.segId(seg);
                    const is_center = (lay.position == .center) and segmod.isRole(id, center_slot_ids);
                    // Center slots split remaining budget evenly, no gap.
                    const w: u16 = if (is_center)
                        center_row.centerShare(remaining, center_count, center_idx)
                    else
                        measureSegmentWidth(s, fr, id);
                    if (widthChanged(s, id, w)) plan.reflow = true;
                    claimed = claimed +% w +% (if (is_center) 0 else scaled_spacing);
                    plan.push(.{
                        .id = id,
                        .w = w,
                        .omit_gap = is_center,
                        .center_idx = center_idx,
                        .repaintable = isSegmentRepaintable(s, id),
                        .self_ticking = segmod.isRole(id, self_ticking_ids),
                    });
                    if (is_center) center_idx += 1;
                }
            },
            .right => {
                // Layout right cluster backwards, pushed in paint order.
                const start = plan.cluster.ridx;
                plan.cluster.ridx += lay.segments.items.len;
                const widths: ?[]const u16 = if (plan.cluster.count > max_right_segments)
                    null // overflowed the scratch: fall back to measure-at-draw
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
                    // Saturating: a pathological width sum clamps at 0.
                    cur_x = cur_x -| seg_w;
                    if (pending_gap) cur_x = cur_x -| scaled_spacing;
                    plan.push(.{
                        .id = id,
                        .w = seg_w,
                        .x = cur_x,
                        .repaintable = isSegmentRepaintable(s, id),
                        .self_ticking = segmod.isRole(id, self_ticking_ids),
                        .is_right = true,
                        // LAST index pushed = leftmost = layout start.
                        .right_layout_start = i == n - 1,
                    });
                    pending_gap = true;
                }
                plan.cluster.right_x = cur_x;
            },
        }
    }
}

/// Paints the solved plan in order (right-cluster positions already baked in).
pub fn paintRowPlan(s: *State, ctx: *segmod.DrawCtx, plan: *const RowPlan, is_full_redraw: bool) void {
    // Use spacing solved earlier rather than re-deriving.
    const scaled_spacing = plan.cluster.scaled_spacing;
    // Left/center advance threaded separately; right slots carry final x.
    var x: u16 = 0;
    var pending_gap = false;

    s.clicks.len = 0;
    for (plan.slots[0..plan.len]) |slot| {
        // Record ticker scope and click bound at actual paint coordinates.
        const slot_x = if (slot.is_right) slot.x else x;
        if (slot.self_ticking) recordSelfTickerScope(s, slot.id, slot_x, slot.w);
        recordClickBound(s, slot.id, slot_x, slot.w);

        if (!slot.repaintable) {
            // Reserved space only; plain += so overflow is not hidden.
            if (!slot.is_right) {
                x += slot.w;
                if (!slot.omit_gap) x += scaled_spacing;
            } else {
                pending_gap = true;
            }
            continue;
        }

        if (!is_full_redraw) {
            // Left/center clear includes trailing gap.
            const clear_w = if (slot.is_right or slot.omit_gap) slot.w else slot.w +| scaled_spacing;
            clearRegion(s, slot_x, clear_w);
        }

        if (slot.is_right) {
            // New right layout starts a fresh gap run.
            if (slot.right_layout_start) pending_gap = false;
            const drawn = drawSegment(s, ctx, slot.id, slot.x, slot.w);
            if (drawn.drew and pending_gap) clearRegion(s, slot.x +| slot.w, scaled_spacing);
            // Failed draw still occupies slot width.
            pending_gap = true;
            // Failed draws stay dirty for retry.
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
