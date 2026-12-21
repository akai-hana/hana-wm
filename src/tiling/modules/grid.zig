//! Grid layout: equal cells, rigid or relaxed last row.

const tiling = @import("tiling");
const model = @import("model");

const variants = [_]tiling.Variant{
    .{ .name = "rigid", .indicator = "[#]" },
    .{ .name = "relaxed", .indicator = "[~]" },
};

const variant_relaxed: u8 = tiling.variantIndex(&variants, "relaxed");

inline fn paneCell(total: u16, count: u16, gap: u16) u16 {
    return (total -| (count + 1) *| gap) / count;
}

fn compute(v: *const tiling.View, out: *tiling.List) void {
    const ctx = tiling.LayoutCtx.init(v, out);
    const n = v.order.len;
    const m = ctx.m;
    const grid = calcGridShape(n);
    const bm = model.doubledBorder(m);
    const screen_w = tiling.waWidth(v.workarea);
    const screen_h = tiling.waHeight(v.workarea);
    const cell_w = paneCell(screen_w, grid.cols, m.gap);
    const cell_h = paneCell(screen_h, grid.rows, m.gap);
    if (!tiling.insetFits(cell_w, cell_h, bm)) {
        tiling.emitAllHidden(out, v.order);
        return;
    }
    const win_h = tiling.shrinkCapped(cell_h, bm);
    const win_w = tiling.shrinkCapped(cell_w, bm);
    const wa_y: u16 = @intCast(tiling.waY(v.workarea));

    const last_row_count = n % grid.cols;
    const partial_cell_w: u16 = if (v.params.variant_idx == variant_relaxed and last_row_count != 0)
        paneCell(screen_w, @intCast(last_row_count), m.gap)
    else
        cell_w;
    const partial_win_w: u16 = tiling.shrinkCapped(partial_cell_w, bm);

    for (v.order, 0..) |win, i| {
        const col: u16 = @intCast(i % grid.cols);
        const row: u16 = @intCast(i / grid.cols);
        const is_partial_row = last_row_count != 0 and row == grid.rows - 1;
        const spacing_w: u16 = if (is_partial_row) partial_cell_w else cell_w;
        tiling.emitRect(
            v,
            out,
            win,
            @as(i32, @intCast(m.gap +| tiling.cellStride(spacing_w, m.gap, col))) + tiling.waX(v.workarea),
            @intCast(wa_y +| m.gap +| tiling.cellStride(cell_h, m.gap, row)),
            if (is_partial_row) partial_win_w else win_w,
            win_h,
        );
    }
}

inline fn calcGridShape(n: usize) struct { cols: u16, rows: u16 } {
    if (n == 3) return .{ .cols = 3, .rows = 1 };
    var cols: u16 = 1;
    while (@as(usize, cols) * cols < n) cols += 1;
    return .{ .cols = cols, .rows = @intCast((n + cols - 1) / cols) };
}

pub const module = tiling.layoutModule("grid", "[+]", compute, &variants, .{});
