//! Tiling dispatch engine: model in, placements out; no XCB and no allocation.

const std = @import("std");
const model = @import("model");
const contract = @import("tiling.contract");
const port = @import("layout_port");

pub fn applyHints(rect: model.Rect, h: model.SizeHints) model.Rect {
    if (h.isEmpty()) return rect;
    const base_w: u16 = if (h.base_width > 0) h.base_width else h.min_width;
    const base_h: u16 = if (h.base_height > 0) h.base_height else h.min_height;
    var width = snapDimToIncrement(rect.width, base_w, h.inc_width);
    var height = snapDimToIncrement(rect.height, base_h, h.inc_height);
    if (h.max_width > 0) width = @min(width, h.max_width);
    if (h.max_height > 0) height = @min(height, h.max_height);
    const fit = h.aspectFit(width, height);
    width = snapDimToIncrement(fit.width, base_w, h.inc_width);
    height = snapDimToIncrement(fit.height, base_h, h.inc_height);
    if (width == 0 and rect.width > 0) width = 1;
    if (height == 0 and rect.height > 0) height = 1;
    const dx: i16 = @intCast((rect.width -| width) / 2);
    const dy: i16 = @intCast((rect.height -| height) / 2);
    return .{ .x = rect.x +| dx, .y = rect.y +| dy, .width = width, .height = height };
}

inline fn snapDimToIncrement(dim: u16, base: u16, inc: u16) u16 {
    if (inc == 0 or dim <= base) return dim;
    const snapped = base + (dim - base) / inc * inc;
    return if (snapped == 0 and dim > 0) 1 else snapped;
}

pub const View = contract.View;
pub const List = contract.List;
pub const SplitEdge = port.SplitEdge;
pub const SplitPlan = port.SplitPlan;

pub const LayoutCtx = struct {
    v: *const View,
    out: *List,
    m: model.Margins,
    min_dim: u16,

    pub inline fn init(v: *const View, out: *List) LayoutCtx {
        return .{ .v = v, .out = out, .m = v.env.margins, .min_dim = v.env.min_dim };
    }
};

pub fn focusedElse(v: *const View, windows: []const model.WindowId, fallback: model.WindowId) model.WindowId {
    const f = v.focused orelse return fallback;
    if (std.mem.indexOfScalar(model.WindowId, windows, f) == null) return fallback;
    return f;
}

pub inline fn totalInset(gap_amount: u16, m: model.Margins) u16 {
    return gap_amount *| 2 +| model.doubledBorder(m);
}

pub inline fn seamGap(m: model.Margins) u16 {
    return m.gap / 2;
}

pub inline fn shrinkClamped(dim: u16, margin: u16, min_dim: u16) u16 {
    return if (dim > margin) dim - margin else min_dim;
}

pub inline fn shrinkCapped(dim: u16, margin: u16) u16 {
    return @max(dim -| margin, 1);
}

pub inline fn insetRect(x: i32, y: i32, w: u16, h: u16, margin: u16, min_dim: u16) model.Rect {
    return .{
        .x = model.satI16(x),
        .y = model.satI16(y),
        .width = shrinkClamped(w, margin, min_dim),
        .height = shrinkClamped(h, margin, min_dim),
    };
}

pub inline fn insetFits(w: u16, h: u16, margin: u16) bool {
    return w > margin and h > margin;
}

pub const Region = struct { x: i32, y: i32, w: u16, h: u16 };

pub inline fn outerArea(wa: model.Rect, gap: u16) Region {
    return .{
        .x = waX(wa) +| @as(i32, gap),
        .y = waY(wa) +| @as(i32, gap),
        .w = waWidth(wa) -| gap *| 2,
        .h = waHeight(wa) -| gap *| 2,
    };
}

pub inline fn bisectRegion(dim: u16, gap: u16) struct { first: u16, second: u16 } {
    const first = (dim -| gap) / 2;
    return .{ .first = first, .second = dim -| (first +| gap) };
}

pub inline fn waY(wa: model.Rect) i32 {
    return @max(0, wa.y);
}

pub inline fn waX(wa: model.Rect) i32 {
    return @max(0, wa.x);
}

pub inline fn waWidth(wa: model.Rect) u16 {
    return wa.width -| @as(u16, @intCast(@max(0, -@as(i32, wa.x))));
}

pub inline fn waHeight(wa: model.Rect) u16 {
    return wa.height -| @as(u16, @intCast(@max(0, -@as(i32, wa.y))));
}

pub inline fn cellStride(cell: u16, gap: u16, i: u16) u16 {
    return i *| (cell +| gap);
}

inline fn appendPlacement(out: *List, win: model.WindowId, rect: model.Rect, visible: bool) void {
    _ = out.append(.{ .win = win, .rect = rect, .visible = visible });
}

pub inline fn emitView(v: *const View, out: *List, win: model.WindowId, rect: model.Rect) void {
    appendPlacement(out, win, applyHints(rect, v.hintsFor(win)), true);
}

pub inline fn emitRect(v: *const View, out: *List, win: model.WindowId, x: i32, y: i32, w: u16, h: u16) void {
    emitView(v, out, win, .{ .x = model.satI16(x), .y = model.satI16(y), .width = w, .height = h });
}

pub inline fn emitHidden(out: *List, win: model.WindowId) void {
    appendPlacement(out, win, contract.parked_rect, false);
}

pub inline fn emitAllHidden(out: *List, windows: []const model.WindowId) void {
    for (windows) |win| emitHidden(out, win);
}

pub inline fn emitOverflowShare(ctx: LayoutCtx, windows: []const model.WindowId, r: Region) void {
    if (windows.len == 0) return;
    const top = focusedElse(ctx.v, windows, windows[0]);
    const margin = model.doubledBorder(ctx.m);
    const fits = insetFits(r.w, r.h, margin);
    const rect = insetRect(r.x, r.y, r.w, r.h, margin, ctx.min_dim);
    for (windows) |w| {
        if (w == top and fits) emitView(ctx.v, ctx.out, w, rect) else emitHidden(ctx.out, w);
    }
}

const tiling_mods = contract.tiling_mods;

comptime {
    if (tiling_mods.len > std.math.maxInt(u8))
        @compileError("tiling registry exceeds the u8 kind index (max 255 layouts)");
    if (tiling_mods.len > model.max_layouts)
        @compileError("tiling registry exceeds model.max_layouts");
}

pub fn layoutByName(name: []const u8) ?u8 {
    for (tiling_mods, 0..) |m, i| if (std.ascii.eqlIgnoreCase(name, m.name)) return @intCast(i);
    return null;
}

pub fn moduleName(kind: u8) []const u8 {
    if (contract.moduleOf(kind)) |m| return m.name;
    return "";
}

pub fn variantCount(kind: u8) u8 {
    if (contract.moduleOf(kind)) |m| return m.variant_count;
    return 1;
}

pub fn cycleKind(cur: u8, dir: i32, names: []const []const u8) u8 {
    var indices: [model.max_layouts]u8 = undefined;
    var n: usize = 0;
    for (names) |nm| if (layoutByName(nm)) |idx| {
        if (std.mem.indexOfScalar(u8, indices[0..n], idx) != null) continue;
        if (n < indices.len) {
            indices[n] = idx;
            n += 1;
        }
    };
    if (n == 0) return cur;
    for (indices[0..n], 0..) |idx, i| if (idx == cur) return indices[model.wrapIndex(i, dir, n)];
    return indices[if (dir >= 0) 0 else n - 1];
}

pub fn compute(kind: u8, v: *const View, out: *List) void {
    out.clear();
    if (v.order.len == 0) return;
    const m = contract.moduleOf(kind) orelse blk: {
        if (contract.tiling_mods.len == 0) return;
        std.debug.assert(contract.moduleOf(contract.default_kind) != null);
        break :blk contract.moduleOf(contract.default_kind) orelse return;
    };
    const f = m.compute.?;
    f(v, out);
    std.debug.assert(out.len == v.order.len);
    for (out.constSlice(), v.order) |p, win| std.debug.assert(p.win == win);
}

fn variantParse(comptime variants: []const Variant) fn ([]const u8) ?u8 {
    return struct {
        fn parse(str: []const u8) ?u8 {
            for (variants, 0..) |v, i| if (std.mem.eql(u8, str, v.name)) return @intCast(i);
            return null;
        }
    }.parse;
}

pub const Variant = struct {
    name: []const u8,
    indicator: []const u8,
    fifo: bool = false,
};

fn variantIndicators(comptime variants: []const Variant) []const []const u8 {
    const arr = comptime blk: {
        var a: [variants.len][]const u8 = undefined;
        for (variants, 0..) |v, i| a[i] = v.indicator;
        break :blk a;
    };
    return &arr;
}

fn variantFifo(comptime variants: []const Variant) ?u8 {
    for (variants, 0..) |v, i| if (v.fifo) return @intCast(i);
    return null;
}

pub fn variantIndex(comptime variants: []const Variant, comptime vname: []const u8) u8 {
    for (variants, 0..) |v, i| if (comptime std.mem.eql(u8, v.name, vname)) return @intCast(i);
    @compileError("no variant named '" ++ vname ++ "' in this module's variant table");
}

pub fn layoutModule(
    comptime name: []const u8,
    comptime icon: []const u8,
    comptime f: anytype,
    comptime variants: []const Variant,
    comptime extra: contract.Layout,
) contract.Layout {
    comptime {
        if (variants.len > std.math.maxInt(u8))
            @compileError("layout '" ++ name ++ "' has more than 255 variants");
        for (variants, 0..) |a, i| for (variants[i + 1 ..]) |b| {
            if (std.mem.eql(u8, a.name, b.name))
                @compileError("layout '" ++ name ++ "' has duplicate variant name '" ++ a.name ++ "'");
            if (a.fifo and b.fifo)
                @compileError("layout '" ++ name ++ "' marks more than one fifo variant");
        };
    }
    var m = extra;
    m.name = name;
    m.icon = icon;
    m.compute = f;
    m.variant_count = @intCast(variants.len);
    m.fifo_variant = variantFifo(variants);
    m.variant_parse = if (variants.len == 0) null else variantParse(variants);
    m.indicators = if (variants.len == 0) null else variantIndicators(variants);
    return m;
}

fn moveTiled(list: anytype, win: model.WindowId, from: usize, to: usize) void {
    list.orderedRemove(from);
    _ = list.insert(to, win);
}

pub fn reorderTiled(m: *model.Model, win: model.WindowId, idx_in: usize) void {
    const h = model.findHome(m, win) orelse return;
    const list = &m.ws[h.index].tiled_order;
    const from = list.indexOfScalar(win) orelse return;
    moveTiled(list, win, from, @min(idx_in, list.len - 1));
}

pub fn stepTiled(m: *model.Model, win: model.WindowId, dir: i32) void {
    const h = model.findHome(m, win) orelse return;
    const list = &m.ws[h.index].tiled_order;
    const len = list.len;
    if (len < 2) return;
    const from = list.indexOfScalar(win) orelse return;
    moveTiled(list, win, from, model.wrapIndex(from, dir, len));
}

pub fn swapPrimary(m: *model.Model) void {
    const list = &m.ws[m.current.index].tiled_order;
    if (list.len < 2) return;
    const tmp = list.items[0];
    list.items[0] = list.items[1];
    list.items[1] = tmp;
}

pub fn swapFocusedWithPrevious(m: *model.Model) void {
    const focused = m.focused orelse return;
    const ws = &m.ws[m.current.index];
    const list = &ws.tiled_order;
    const mru = ws.focus_mru.constSlice();
    if (list.len < 2 or mru.len < 2 or mru[0] != focused) return;
    const prev = mru[1];
    if (prev == focused) return;
    const i = list.indexOfScalar(focused) orelse return;
    const j = list.indexOfScalar(prev) orelse return;
    list.items[i] = prev;
    list.items[j] = focused;
}

pub fn adjustPrimaryWidth(m: *model.Model, delta: f32) void {
    const p = m.viewParams();
    p.primary_width = std.math.clamp(p.primary_width + delta, model.min_master_width, model.max_master_width);
}

pub const provider: port.Provider = .{
    .count = tiling_mods.len,
    .compute = compute,
    .status = statusOf,
    .indexByName = layoutByName,
    .nameFor = moduleName,
    .variantCount = variantCount,
    .hasVariantParse = hasVariantParseOf,
    .variantParse = variantParseOf,
    .cycleKind = cycleKind,
    .preReconcile = preReconcileOf,
    .viewport = viewportOf,
    .spawnHeadSlot = spawnHeadSlotOf,
    .splitPlan = splitPlanOf,
    .reorderTiled = reorderTiled,
    .stepTiled = stepTiled,
    .swapFocusedWithPrevious = swapFocusedWithPrevious,
    .adjustPrimaryWidth = adjustPrimaryWidth,
};

fn statusOf(kind: u8) port.Status {
    const md = contract.moduleOf(kind) orelse return .{};
    return .{
        .active = true,
        .name = md.name,
        .icon = md.icon,
        .variant_count = md.variant_count,
        .variant_indicators = md.indicators,
    };
}

fn variantParseOf(kind: u8, value: []const u8) ?u8 {
    const md = contract.moduleOf(kind) orelse return null;
    const f = md.variant_parse orelse return null;
    return f(value);
}

fn hasVariantParseOf(kind: u8) bool {
    const md = contract.moduleOf(kind) orelse return false;
    return md.variant_parse != null;
}

fn preReconcileOf(kind: u8, params: model.LayoutParams, count: usize, wa_width: u16) ?model.LayoutParams {
    const md = contract.moduleOf(kind) orelse return null;
    const f = md.preReconcile orelse return null;
    return f(params, count, wa_width);
}

fn viewportOf(kind: u8, count: usize, wa_width: u16) ?port.Viewport {
    const md = contract.moduleOf(kind) orelse return null;
    if (md.slotWidth == null or md.maxOffset == null) return null;
    const slot_w = md.slotWidth.?(wa_width);
    return .{ .slot_w = slot_w, .max_off = md.maxOffset.?(count, slot_w, wa_width) };
}

fn spawnHeadSlotOf(m: *const model.Model, home: model.WSId) ?usize {
    const p = m.paramsForWs(home);
    const mv = contract.moduleOf(p.kind) orelse return null;
    const v = mv.fifo_variant orelse return null;
    if (p.variant_idx != v) return null;
    if (model.tiledCountOnWs(m, home) <= 1) return null;
    return 0;
}

fn splitPlanOf(
    m: *const model.Model,
    win: model.WindowId,
    edge: port.SplitEdge,
    rect: model.Rect,
    wa: model.Rect,
    primary_on_right: bool,
    kind: u8,
) ?port.SplitPlan {
    const md = contract.moduleOf(kind) orelse return null;
    const f = md.splitPlan orelse return null;
    return f(m, win, edge, rect, wa, primary_on_right);
}
