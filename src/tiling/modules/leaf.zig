//! BSP layout: recursively bisect the longer axis.

const model = @import("model");
const tiling = @import("tiling");
const Region = tiling.Region;

fn compute(v: *const tiling.View, out: *tiling.List) void {
    const ctx = tiling.LayoutCtx.init(v, out);
    tileRegion(ctx, v.order, tiling.outerArea(v.workarea, ctx.m.gap));
}

fn tileRegion(ctx: tiling.LayoutCtx, windows: []const model.WindowId, r: Region) void {
    const n = windows.len;
    const border2: u16 = model.doubledBorder(ctx.m);
    if (!tiling.insetFits(r.w, r.h, border2)) {
        tiling.emitAllHidden(ctx.out, windows);
        return;
    }
    if (n == 1) {
        tiling.emitView(ctx.v, ctx.out, windows[0], tiling.insetRect(r.x, r.y, r.w, r.h, border2, ctx.min_dim));
        return;
    }

    const n_left: usize = n / 2;
    const gap = ctx.m.gap;
    const horizontal = r.w >= r.h;
    const dim: u32 = if (horizontal) r.w else r.h;
    // Floor gap + 2 keeps each split half positive even when min_dim is 0.
    if (dim < @max(@as(u32, ctx.min_dim) * 2 +| @as(u32, gap), @as(u32, gap) + 2)) {
        tiling.emitOverflowShare(ctx, windows, r);
        return;
    }
    const split = tiling.bisectRegion(@intCast(dim), gap);
    const split_offset: i32 = @as(i32, @intCast(split.first +| gap));
    const first = Region{ .x = r.x, .y = r.y, .w = if (horizontal) split.first else r.w, .h = if (horizontal) r.h else split.first };
    const second = if (horizontal)
        Region{ .x = r.x + split_offset, .y = r.y, .w = split.second, .h = r.h }
    else
        Region{ .x = r.x, .y = r.y + split_offset, .w = r.w, .h = split.second };
    tileRegion(ctx, windows[0..n_left], first);
    tileRegion(ctx, windows[n_left..], second);
}

pub const module = tiling.layoutModule("leaf", "BSP", compute, &.{}, .{});
