//! Scroll layout: half-screen slots on a scrollable horizontal strip.

const model = @import("model");
const tiling = @import("tiling");

pub fn slotWidth(screen_w: u16) i32 {
    return @intCast(screen_w / 2);
}

pub fn maxOffset(n: usize, slot_w: i32, screen_w: u16) i32 {
    const n_i32: i32 = @intCast(n);
    const sw_i32: i32 = @intCast(screen_w);
    return @max(0, n_i32 * slot_w - sw_i32);
}

fn compute(v: *const tiling.View, out: *tiling.List) void {
    const ctx = tiling.LayoutCtx.init(v, out);
    const windows = v.order;
    const m = ctx.m;
    const screen_w = tiling.waWidth(v.workarea);
    const screen_h = tiling.waHeight(v.workarea);
    const slot_w: i32 = slotWidth(screen_w);
    if (slot_w < 1) {
        tiling.emitAllHidden(out, windows);
        return;
    }
    const sw_i32: i32 = @intCast(screen_w);
    const scroll: i32 = clampOffset(v.params.viewport_offset, windows.len, screen_w);
    if (!tiling.insetFits(screen_w, screen_h, tiling.totalInset(m.gap, m))) {
        tiling.emitAllHidden(out, windows);
        return;
    }
    const content_h: u16 = tiling.shrinkClamped(screen_h, tiling.totalInset(m.gap, m), ctx.min_dim);
    const win_y: i32 = tiling.waY(v.workarea) +| @as(i32, m.gap);
    const gap_i32: i32 = @intCast(m.gap);
    const gap_half: i32 = @intCast(tiling.seamGap(m));
    const border2: i32 = @as(i32, model.doubledBorder(m));

    for (windows, 0..) |win, i| {
        const slot_left: i32 = @as(i32, @intCast(i)) * slot_w - scroll;
        const left_inset: i32 = if (slot_left <= 0) gap_i32 else gap_half;
        const right_inset: i32 = if (slot_left + slot_w >= sw_i32) gap_i32 else gap_half;
        const x: i32 = slot_left + left_inset;
        const avail: i32 = slot_w - left_inset - right_inset - border2;
        const content_w: u16 = @intCast(@max(avail, 1));

        var clipped_x = x;
        var clipped_w: i32 = @intCast(content_w);
        if (clipped_x < 0) {
            clipped_w += clipped_x;
            clipped_x = 0;
        }
        if (clipped_x + clipped_w > sw_i32) clipped_w = sw_i32 - clipped_x;
        if (clipped_w <= 0) {
            tiling.emitHidden(out, win);
            continue;
        }
        tiling.emitRect(v, out, win, clipped_x + tiling.waX(v.workarea), win_y, @intCast(clipped_w), content_h);
    }
}

inline fn clampToMax(offset: i32, max_off: i32) i32 {
    return @max(0, @min(offset, max_off));
}

fn clampOffset(offset: i32, n: usize, wa_width: u16) i32 {
    return clampToMax(offset, maxOffset(n, slotWidth(wa_width), wa_width));
}

fn preReconcileHook(p: model.LayoutParams, n: usize, wa_width: u16) model.LayoutParams {
    const max_off = maxOffset(n, slotWidth(wa_width), wa_width);
    var next = p;
    if (n > next.viewport_prev_count) next.viewport_offset = max_off;
    next.viewport_offset = clampToMax(next.viewport_offset, max_off);
    next.viewport_prev_count = @intCast(n);
    return next;
}

pub const module = tiling.layoutModule("scroll", "[|]", compute, &.{}, .{
    .slotWidth = slotWidth,
    .maxOffset = maxOffset,
    .preReconcile = preReconcileHook,
});
