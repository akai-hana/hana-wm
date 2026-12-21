//! Fibonacci spiral layout: each window takes half the remaining area.

const model = @import("model");
const tiling = @import("tiling");
const shrinkCapped = tiling.shrinkCapped;
const Region = tiling.Region;

const SpiralDirection = enum(u2) {
    right,
    down,
    left,
    up,

    const Step = struct { split_x: bool, forward: bool };
    const steps = [_]Step{
        .{ .split_x = true, .forward = true },
        .{ .split_x = false, .forward = true },
        .{ .split_x = true, .forward = false },
        .{ .split_x = false, .forward = false },
    };

    inline fn step(self: SpiralDirection) Step {
        return steps[@backingInt(self)];
    }

    inline fn next(self: SpiralDirection) SpiralDirection {
        return @fromBackingInt(@intCast(@backingInt(self) +% 1));
    }
};

fn compute(v: *const tiling.View, out: *tiling.List) void {
    const ctx = tiling.LayoutCtx.init(v, out);
    const m = ctx.m;
    // Geometry-only overflow gate; min_dim applies at emission via shrinkCapped.
    const min_region = @max(tiling.totalInset(m.gap, m), m.gap + 2);
    var cur = tiling.outerArea(v.workarea, m.gap);
    var dir: SpiralDirection = .right;

    const windows = v.order;
    for (windows, 0..) |win, i| {
        const last = i == windows.len - 1;
        if (last or cur.w < min_region or cur.h < min_region) {
            tiling.emitOverflowShare(ctx, windows[i..], cur);
            return;
        }
        splitAndAdvance(ctx, win, dir, &cur);
        dir = dir.next();
    }
}

inline fn splitAndAdvance(ctx: tiling.LayoutCtx, win: model.WindowId, dir: SpiralDirection, cur: *Region) void {
    const m = ctx.m;
    const border2 = model.doubledBorder(m);
    const gap = m.gap;
    const step = dir.step();
    const split_x = step.split_x;
    const forward = step.forward;
    const dim: u16 = if (split_x) cur.w else cur.h;
    const win_dim = tiling.bisectRegion(dim, gap).first;
    const off: u16 = if (forward) 0 else dim - win_dim;
    const off_x: i32 = if (split_x) @intCast(off) else 0;
    const off_y: i32 = if (split_x) 0 else @intCast(off);

    const strip_w = if (split_x) win_dim else cur.w;
    const strip_h = if (split_x) cur.h else win_dim;
    const w = shrinkCapped(strip_w, border2);
    const h = shrinkCapped(strip_h, border2);
    tiling.emitRect(ctx.v, ctx.out, win, cur.x + off_x, cur.y + off_y, w, h);
    if (split_x) {
        if (forward) cur.x += @intCast(win_dim + gap);
        cur.w = cur.w -| (win_dim + gap);
    } else {
        if (forward) cur.y += @intCast(win_dim + gap);
        cur.h = cur.h -| (win_dim + gap);
    }
}

pub const module = tiling.layoutModule("fibonacci", "[@]", compute, &.{}, .{});
