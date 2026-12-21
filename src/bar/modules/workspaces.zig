//! Workspace tag indicator: labels and activity glyphs on the status bar.

const std = @import("std");

const types = @import("types");
const bar_config = @import("bar.config");
const drawing = @import("drawing");
const query = @import("query");
const window = @import("window");
const focus = @import("focus");
const build_options = @import("build_options");
const segmod = @import("segment");
const contract = @import("bar.contract");
const model = @import("model");

const workspace_labels: [model.max_workspaces][]const u8 = blk: {
    @setEvalBranchQuota(10_000);
    var labels: [model.max_workspaces][]const u8 = undefined;
    for (&labels, 1..) |*label, i| label.* = std.fmt.comptimePrint("{d}", .{i});
    break :blk labels;
};

/// Reserve used before the first paint; zero when the workspaces module is
/// absent entirely.
const fallback_width: u16 = 270;

/// All-view collapses every tag into one "花" cell. The current/all-active
/// pair keys the cache because the selected tag may measure bold.
const all_view_label = "花";
const TagsState = struct {
    label_widths: [workspace_labels.len]u16 = @splat(0),
    ws_width: u16 = 0,
    cache_valid: bool = false,
    cache_ws_current: u8 = 0,
    cache_ws_all_active: bool = false,
    all_view_label_width: u16 = 0,
    all_view_cell_width: u16 = 0,
    cached_ind_x_off: u16 = 0,
    cached_ind_y: u16 = 0,
};
var g: TagsState = .{};

inline fn getLabel(i: usize, config: *const bar_config.Config) []const u8 {
    if (i < config.workspace_icons.items.len) return config.workspace_icons.items[i];
    if (i < workspace_labels.len) return workspace_labels[i];
    return "?";
}

fn invalidate() void {
    g.cache_valid = false;
}

fn ensureCache(
    dc: *drawing.DrawContext,
    config: *const bar_config.Config,
    height: u16,
    ws_current: u8,
    ws_all_active: bool,
) void {
    if (g.cache_valid and g.cache_ws_current == ws_current and g.cache_ws_all_active == ws_all_active) return;
    const count = @min(query.getWorkspaceCount(), g.label_widths.len);
    // Each label uses its per-state styling; selected may be bold.
    for (g.label_widths[0..count], 0..) |*w, i| {
        const is_current = ws_all_active or (i == ws_current);
        w.* = dc.measureTextWidthStyled(getLabel(i, config), config.workspaceIconProps(is_current));
    }
    g.ws_width = config.scaledWorkspaceWidth(height);
    g.all_view_label_width = dc.measureTextWidthStyled(all_view_label, config.workspaceIconProps(true));
    g.all_view_cell_width = @max(g.ws_width, g.all_view_label_width);
    g.cache_valid = true;
    g.cache_ws_current = ws_current;
    g.cache_ws_all_active = ws_all_active;

    const ind_size = config.scaledIndicatorSize(height);
    const pos = indicatorPos(
        g.ws_width,
        height,
        ind_size,
        ind_size,
        config.indicator_location,
        config.indicator_padding,
    );
    g.cached_ind_x_off = pos.x;
    g.cached_ind_y = pos.y;
}

fn indicatorPos(
    cell_w: u16,
    bar_height: u16,
    item_w: u16,
    item_h: u16,
    location: bar_config.IndicatorLocation,
    padding: f32,
) struct { x: u16, y: u16 } {
    const cw: f32 = @floatFromInt(cell_w);
    const bh: f32 = @floatFromInt(bar_height);

    const corner: struct { x: f32, y: f32 } = switch (location) {
        .left => .{ .x = 0.0, .y = 0.5 },
        .right => .{ .x = 1.0, .y = 0.5 },
        .up => .{ .x = 0.5, .y = 0.0 },
        .down => .{ .x = 0.5, .y = 1.0 },
        .up_left => .{ .x = 0.0, .y = 0.0 },
        .up_right => .{ .x = 1.0, .y = 0.0 },
        .down_left => .{ .x = 0.0, .y = 1.0 },
        .down_right => .{ .x = 1.0, .y = 1.0 },
    };

    const ax: f32 = corner.x + padding * (0.5 - corner.x);
    const ay: f32 = corner.y + padding * (0.5 - corner.y);

    const iw: f32 = @floatFromInt(item_w);
    const ih: f32 = @floatFromInt(item_h);
    const ix: u16 = @intCast(@max(0, @as(i32, @intFromFloat(@round(ax * cw - iw / 2.0)))));
    const iy: u16 = @intCast(@max(0, @as(i32, @intFromFloat(@round(ay * bh - ih / 2.0)))));
    return .{ .x = ix, .y = iy };
}

/// Draws one tag cell: background, centered label, optional indicator glyph.
fn drawCell(
    dc: *drawing.DrawContext,
    config: *const bar_config.Config,
    height: u16,
    x: u16,
    cell_w: u16,
    label: []const u8,
    label_w: u16,
    has_windows: bool,
    is_current: bool,
) !void {
    const bg = if (is_current) config.selected_bg else config.bg;
    const fg = config.workspaceTextFg(is_current);

    dc.paintSegmentBg(config, x, 0, cell_w, height, bg);

    const text_x = x + (cell_w -| label_w) / 2;
    dc.drawTextStyled(text_x, dc.baselineY(height), label, fg, config.workspaceIconProps(is_current));

    if (has_windows) {
        const glyph = if (is_current)
            config.indicator_focused orelse types.default_indicator_focused
        else
            config.indicator_unfocused orelse types.default_indicator_unfocused;
        const color = config.workspaceIndicatorColor(is_current);
        try dc.drawTextSized(x + g.cached_ind_x_off, g.cached_ind_y, glyph, config.scaledIndicatorSize(height), color);
    }
}

fn anyWorkspaceHasWindows(ws_has_windows: []const bool) bool {
    for (ws_has_windows) |hw| if (hw) return true;
    return false;
}

/// Draws tags; all-view collapses them into one current "花" cell.
fn drawFrame(
    dc: *drawing.DrawContext,
    config: *const bar_config.Config,
    height: u16,
    start_x: u16,
    ws_current: u8,
    ws_has_windows: []const bool,
    ws_all_active: bool,
) !contract.Painted {
    if (ws_has_windows.len == 0) return contract.Painted.nothing(start_x);
    ensureCache(dc, config, height, ws_current, ws_all_active);
    var x = start_x;

    if (ws_all_active) {
        try drawCell(
            dc,
            config,
            height,
            x,
            g.all_view_cell_width,
            all_view_label,
            g.all_view_label_width,
            anyWorkspaceHasWindows(ws_has_windows),
            true,
        );
        x += g.all_view_cell_width;
        return contract.Painted.span(start_x, x);
    }

    for (ws_has_windows, 0..) |has_windows, i| {
        try drawCell(dc, config, height, x, g.ws_width, getLabel(i, config), g.label_widths[i], has_windows, i == ws_current);
        x += g.ws_width;
    }
    return contract.Painted.span(start_x, x);
}

fn draw(ctx: *segmod.DrawCtx, start_x: u16) !contract.Painted {
    const f = ctx.frame;
    return drawFrame(
        ctx.dc,
        ctx.config,
        ctx.height,
        start_x,
        f.current_workspace,
        f.workspace_has_windows,
        f.is_all_view_active,
    );
}

fn cellWidth() u16 {
    return g.ws_width;
}

fn naturalWidthHook(f: *const contract.Frame, _: u16) u16 {
    // Without the workspaces module the bar never fills workspace_count.
    if (comptime !build_options.has_workspaces) return 0;
    if (f.workspace_count == 0) return fallback_width;
    if (f.is_all_view_active) {
        if (g.all_view_cell_width > 0) return g.all_view_cell_width;
        return fallback_width;
    }
    const cell_w = cellWidth();
    if (cell_w > 0) {
        // Widen before multiplying; clamp to u16 bar width.
        const total: u64 = @as(u64, f.workspace_count) * @as(u64, cell_w);
        return @intCast(@min(total, std.math.maxInt(u16)));
    }
    return fallback_width;
}

fn resolveWorkspaceClick(offset: u16) ?usize {
    if (query.isAllViewActive()) return null;
    const cell_w = cellWidth();
    if (cell_w == 0) return null;
    if (!build_options.has_workspaces) return null;
    const idx: usize = @intCast(offset / cell_w);
    if (idx >= query.getWorkspaceCount()) return null;
    return idx;
}

fn onClickHook(ctx: *const contract.ClickCtx) bool {
    const idx = resolveWorkspaceClick(ctx.offset) orelse return true;
    if (ctx.is_left) {
        window.callHook(.switchWorkspace, .{@as(u8, @intCast(idx))});
    } else if (ctx.is_right) {
        const win = focus.getFocused() orelse return true;
        window.callHook(.moveToWorkspace, .{ win, @as(u8, @intCast(idx)) });
    }
    return true;
}

pub const module = segmod.module("workspaces", draw, null, .{
    .mode = .self_measured,
    .dirty_sources = .{ .frame = true },
    .invalidate = invalidate,
    .invalidateReloadCaches = invalidate,
    .natural_width = naturalWidthHook,
    .on_click = onClickHook,
});
