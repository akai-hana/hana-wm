//! Monocle layout: stack all windows fullscreen with optional gap insets.

const tiling = @import("tiling");

const variants = [_]tiling.Variant{
    .{ .name = "gapless", .indicator = "<->" },
    .{ .name = "gaps", .indicator = ">-<" },
};

const variant_gaps: u8 = tiling.variantIndex(&variants, "gaps");

fn compute(v: *const tiling.View, out: *tiling.List) void {
    const ctx = tiling.LayoutCtx.init(v, out);
    const m = ctx.m;
    const inset: u16 = if (v.params.variant_idx == variant_gaps) m.gap else 0;
    const total_margin = tiling.totalInset(inset, m);
    const top_win = tiling.focusedElse(v, v.order, v.order[v.order.len - 1]);
    const top_rect = tiling.insetRect(
        tiling.waX(v.workarea) + @as(i32, inset),
        tiling.waY(v.workarea) +| @as(i32, inset),
        tiling.waWidth(v.workarea),
        tiling.waHeight(v.workarea),
        total_margin,
        ctx.min_dim,
    );
    const fits = tiling.insetFits(tiling.waWidth(v.workarea), tiling.waHeight(v.workarea), total_margin);
    for (v.order) |win| {
        if (win == top_win and fits) tiling.emitView(v, out, win, top_rect) else tiling.emitHidden(out, win);
    }
}

pub const module = tiling.layoutModule("monocle", "[M]", compute, &variants, .{});
