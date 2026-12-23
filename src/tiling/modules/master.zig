//! Master-stack layout: master + stack panes, overflow into a column-major grid.

const std = @import("std");
const model = @import("model");
const tiling = @import("tiling");
const scaling = @import("scaling");

// Positive balance gives the stack's top pane extra weight; negative gives
// the bottom pane extra weight. Weights are relative to one per pane.
const StackBoost = struct {
    top: f32 = 0,
    bottom: f32 = 0,

    inline fn isZero(self: StackBoost) bool {
        return self.top == 0 and self.bottom == 0;
    }

    inline fn fromBalance(balance: f32) StackBoost {
        return .{ .top = @max(0, balance), .bottom = @max(0, -balance) };
    }
};

fn compute(v: *const tiling.View, out: *tiling.List) void {
    const windows = v.order;
    const n = windows.len;
    const ctx = tiling.LayoutCtx.init(v, out);
    const margins = ctx.m;
    const screen_w = tiling.waWidth(v.workarea);
    const screen_h = tiling.waHeight(v.workarea);
    if (!tiling.insetFits(screen_w, screen_h, tiling.totalInset(margins.gap, margins))) {
        tiling.emitAllHidden(ctx.out, windows);
        return;
    }
    // Floor the row pitch denominator so a zero min_dim/gap/border Env cannot panic.
    const space_per_window: u16 = ctx.min_dim +| rowPitch(margins);
    const available: u32 = @as(u32, screen_h) -| @as(u32, margins.gap);
    const row_fit: u16 = @intCast(@max(1, available / @max(1, @as(u32, space_per_window))));
    const master_n: u16 = @intCast(@max(1, @min(@min(v.params.primary_count, n), row_fit)));
    const stack_n: u16 = @intCast(n - master_n);
    const stack_windows = windows[master_n..];
    const y: u16 = @intCast(tiling.waY(v.workarea));

    const master_w_frac: u16 = if (stack_n > 0)
        scaling.roundToU16(@as(f32, @floatFromInt(screen_w)) * v.params.primary_width, 0.0)
    else
        screen_w;

    const is_primary_on_right = ctx.v.env.primary_on_right;
    const stack_pane_w: u16 = screen_w -| master_w_frac;
    const natural_stack_w: u16 = minStackWidth(ctx, stack_windows);
    const stack_w: u16 = if (natural_stack_w > 0 and natural_stack_w < stack_pane_w) natural_stack_w else stack_pane_w;
    const master_w: u16 = screen_w -| stack_w;
    const master_x: u16 = if (is_primary_on_right) screen_w -| master_w else 0;

    // A non-empty stack reserves the seam gap plus a row pitch so the primary
    // column and stack never share borders.
    const master_margin = if (stack_n > 0) stackSeamMargin(margins) else tiling.totalInset(margins.gap, margins);
    if (master_w > master_margin) {
        const master_inner_w = tiling.shrinkClamped(master_w, master_margin, ctx.min_dim);
        tileColumn(ctx, windows[0..master_n], master_x +| margins.gap, y, screen_h, master_inner_w, .{});
    } else {
        tiling.emitAllHidden(ctx.out, windows[0..master_n]);
    }

    if (stack_n == 0) return;
    const stack_origin: u16 = if (is_primary_on_right) margins.gap else master_w;
    tileStack(ctx, stack_windows, stack_origin, y, stack_w, screen_h, row_fit, StackBoost.fromBalance(v.params.secondary_balance));
}

fn tileColumn(ctx: tiling.LayoutCtx, windows: []const model.WindowId, x: u16, y_offset: u16, h: u16, inner_w: u16, boost: StackBoost) void {
    const count: u16 = @intCast(windows.len);
    const avail = calcAvailableHeight(h, count, ctx.m);
    // Sized by the store, not per-workspace cap: all-view lays out every workspace.
    var heights_buf: [model.store_capacity]u16 = undefined;
    const heights = heights_buf[0..windows.len];
    const used = fillHeights(ctx, windows, avail, boost, heights);
    if (used > avail or std.mem.indexOfScalar(u16, heights, 0) != null) {
        tiling.emitAllHidden(ctx.out, windows);
        return;
    }
    const dead_space: u32 = @as(u32, avail) -| used;
    const pad_top: u16 = @intCast(dead_space / 2);
    var y: u16 = y_offset +| ctx.m.gap +| pad_top;
    const row_pitch = rowPitch(ctx.m);
    for (windows, 0..) |win, i| {
        emitRow(ctx, win, x, y, inner_w, heights[i]);
        y = y +| heights[i] +| row_pitch;
    }
}

/// Per-window height assignment: first pin panes whose max height is below
/// their fair share, then distribute the remaining height among uncapped panes
/// using either equal chunks or cumulative-rounded boost weights.
const FillSlot = struct { max_h: u16 = 0, capped: bool = false };

fn fillHeights(ctx: tiling.LayoutCtx, windows: []const model.WindowId, avail: u16, boost: StackBoost, out: []u16) u32 {
    const n: u16 = @intCast(windows.len);
    const zero_boost = boost.isZero();
    var slots_buf: [model.store_capacity]FillSlot = @splat(.{});
    const slots = slots_buf[0..windows.len];
    for (windows, 0..) |win, i| slots[i].max_h = ctx.v.hintsFor(win).max_height;
    var rem_avail = avail;
    var rem_weight: f32 = @as(f32, @floatFromInt(n)) + boost.top + boost.bottom;
    var rem_count = n;

    var pinned = true;
    while (pinned and rem_count > 0) {
        pinned = false;
        for (windows, 0..) |_, i| {
            if (slots[i].capped) continue;
            const w_i: f32 = windowWeight(@intCast(i), n, boost);
            const fair: u16 = @intFromFloat(@as(f32, @floatFromInt(rem_avail)) * w_i / rem_weight);
            if (slots[i].max_h > 0 and slots[i].max_h <= fair) {
                out[i] = @max(ctx.min_dim, slots[i].max_h);
                slots[i].capped = true;
                rem_avail -|= out[i];
                rem_weight -= w_i;
                rem_count -= 1;
                pinned = true;
            }
        }
    }

    // Three rounding schemes stay separate: even-split chunks, cumulative-round
    // boost boundaries, and exact capped hints.
    var cum: f32 = 0;
    var prev_px: f32 = 0;
    var seen: u16 = 0;
    for (windows, 0..) |_, i| {
        if (slots[i].capped) continue;
        if (zero_boost) {
            out[i] = windowHeight(seen, rem_count, rem_avail, ctx.min_dim);
            seen += 1;
        } else {
            cum += windowWeight(@intCast(i), n, boost);
            const px: f32 = @round(@as(f32, @floatFromInt(rem_avail)) * cum / rem_weight);
            out[i] = @max(ctx.min_dim, @as(u16, @intFromFloat(@max(@as(f32, 0), px - prev_px))));
            prev_px = px;
        }
    }

    var total: u32 = 0;
    for (out) |h| total += h;
    return total;
}

inline fn windowWeight(i: u16, count: u16, boost: StackBoost) f32 {
    var w: f32 = 1.0;
    if (i == 0) w += boost.top;
    if (i == count - 1) w += boost.bottom;
    return w;
}

inline fn stackSeamMargin(margins: model.Margins) u16 {
    return tiling.seamGap(margins) +| rowPitch(margins);
}

inline fn rowPitch(margins: model.Margins) u16 {
    return margins.gap +| model.doubledBorder(margins);
}

fn minStackWidth(ctx: tiling.LayoutCtx, windows: []const model.WindowId) u16 {
    var widest_bounded: u16 = 0;
    for (windows) |win| {
        const max_w = ctx.v.hintsFor(win).max_width;
        if (max_w == 0) continue;
        widest_bounded = @max(widest_bounded, @max(ctx.min_dim, max_w));
    }
    if (widest_bounded == 0) return 0;
    return widest_bounded +| stackSeamMargin(ctx.m);
}

fn tileStack(ctx: tiling.LayoutCtx, windows: []const model.WindowId, x: u16, y_offset: u16, w: u16, h: u16, row_fit: u16, boost: StackBoost) void {
    if (w <= stackSeamMargin(ctx.m)) {
        tiling.emitAllHidden(ctx.out, windows);
        return;
    }
    const stack_n: u16 = @intCast(windows.len);
    if (stack_n <= row_fit) {
        const stack_inner_w = tiling.shrinkClamped(w, stackSeamMargin(ctx.m), ctx.min_dim);
        tileColumn(ctx, windows, x +| tiling.seamGap(ctx.m), y_offset, h, stack_inner_w, boost);
        return;
    }
    tileStackExtra(ctx, windows, x, y_offset, w, h, row_fit);
}

/// Overflow stack: wrap rows into a column-major grid. `max_fit` panes fill
/// the first column, the next `max_fit` the second, and so on; rows with fewer
/// panes than columns stop early so the grid stays compact.
fn tileStackExtra(ctx: tiling.LayoutCtx, windows: []const model.WindowId, x: u16, y_offset: u16, w: u16, h: u16, max_fit: u16) void {
    const stack_n: u16 = @intCast(windows.len);
    const row_avail = calcAvailableHeight(h, max_fit, ctx.m);
    if (row_avail < @max(max_fit, max_fit *| ctx.min_dim)) {
        tiling.emitAllHidden(ctx.out, windows);
        return;
    }
    std.debug.assert(row_avail >= max_fit);

    const min_col_w: u16 = ctx.min_dim +| model.doubledBorder(ctx.m);
    // Budget the leading seam out so the last column stays inside the pane.
    const usable_w = w -| tiling.seamGap(ctx.m);
    const cols_by_width: u16 = @max(1, (usable_w +| ctx.m.gap) / @max(1, min_col_w +| ctx.m.gap));

    for (windows, 0..) |win, index| {
        const i: u16 = @intCast(index);
        const row: u16 = i % max_fit;
        const col: u16 = i / max_fit;
        const cols_by_count: u16 = (stack_n - row + max_fit - 1) / max_fit;
        const cols_in_row: u16 = @max(1, @min(cols_by_count, cols_by_width));
        if (col >= cols_in_row) {
            tiling.emitHidden(ctx.out, win);
            continue;
        }

        const gaps_in_row = tiling.seamGap(ctx.m) +| ctx.m.gap *| cols_in_row;
        const row_total_w: u16 = if (w > gaps_in_row) w - gaps_in_row else @min(cols_in_row *| min_col_w, w);
        const col_w = row_total_w / cols_in_row;
        if (col_w <= model.doubledBorder(ctx.m)) {
            tiling.emitHidden(ctx.out, win);
            continue;
        }
        const col_inner_w = tiling.shrinkClamped(col_w, model.doubledBorder(ctx.m), ctx.min_dim);
        const y_pos = y_offset +| ctx.m.gap +|
            @as(u16, @intCast(@as(u32, row) * @as(u32, row_avail) / @as(u32, max_fit))) +|
            row *| rowPitch(ctx.m);
        const row_h = windowHeight(row, max_fit, row_avail, ctx.min_dim);
        emitRow(ctx, win, x +| tiling.seamGap(ctx.m) +| tiling.cellStride(col_w, ctx.m.gap, col), y_pos, col_inner_w, row_h);
    }
}

inline fn emitRow(ctx: tiling.LayoutCtx, win: model.WindowId, px: u16, py: u16, w: u16, h: u16) void {
    std.debug.assert(w >= 1 and h >= 1);
    tiling.emitRect(ctx.v, ctx.out, win, @as(i32, @intCast(px)) + tiling.waX(ctx.v.workarea), @intCast(py), w, h);
}

inline fn calcAvailableHeight(total_h: u16, count: u16, margins: model.Margins) u16 {
    const overhead = margins.gap +| count *| rowPitch(margins);
    return total_h -| overhead;
}

inline fn windowHeight(i: u16, count: u16, available: u16, min_dim: u16) u16 {
    const hi: u32 = (@as(u32, i) + 1) * @as(u32, available) / @as(u32, count);
    const lo: u32 = @as(u32, i) * @as(u32, available) / @as(u32, count);
    return @max(min_dim, @as(u16, @intCast(hi - lo)));
}

/// Return the resize knob and starting fraction for a split gesture, or null
/// when the edge or slot cannot be adjusted (e.g. stack top/bottom simplify
/// to a balance knob, and outer edges are left to the layout).
fn splitPlan(margins: *const model.Model, win: model.WindowId, edge: tiling.SplitEdge, rect: model.Rect, wa: model.Rect, primary_on_right: bool) ?tiling.SplitPlan {
    const p = margins.viewParamsConst().*;
    const base: tiling.SplitPlan = .{ .sign = if (primary_on_right) -1 else 1, .start = 0, .wa_w = @floatFromInt(wa.width), .wa_h = @floatFromInt(wa.height) };
    switch (edge) {
        .left, .right => {
            var s = base;
            s.knob = .primary;
            s.start = p.primary_width;
            return s;
        },
        .top, .bottom => {
            // Slot index comes from the layout's own order so all-view resolves too.
            var order_buf: [model.store_capacity]model.WindowId = undefined;
            const order = order_buf[0..model.tiledOrderOnWs(margins, margins.current, &order_buf)];
            const idx = std.mem.indexOfScalar(model.WindowId, order, win) orelse return null;
            if (idx < p.primary_count) return null;
            const outer = if (edge == .top)
                rect.y <= wa.y
            else
                @as(i32, rect.y) +| @as(i32, rect.height) >= wa.y +| @as(i32, wa.height);
            if (outer) return null;
            var s = base;
            s.knob = .balance;
            s.start = p.secondary_balance;
            return s;
        },
    }
}

const variants = [_]tiling.Variant{ .{ .name = "lifo", .indicator = "[N]" }, .{ .name = "fifo", .indicator = "=N=", .fifo = true } };

pub const module = tiling.layoutModule("master", "[]=", compute, &variants, .{ .splitPlan = splitPlan });
