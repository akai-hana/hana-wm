//! Bar config fragment: [bar] subtree, scalar knobs, non-scalar structures,
//! and [bar.properties] segment styling.

const std = @import("std");
const log = std.log.scoped(.bar_config);
const build_options = @import("build_options");
const model = @import("model");
const parser = @import("parser");
const scaling = @import("scaling");
const types = @import("types");
const knob = @import("knob");
const color = @import("color");
const segmod = @import("segment");

pub const IndicatorLocation = enum {
    up,
    down,
    left,
    right,
    up_left,
    up_right,
    down_left,
    down_right,

    pub const string_map = std.StaticStringMap(IndicatorLocation).initComptime(.{
        .{ "up", .up },                 .{ "down", .down },
        .{ "left", .left },             .{ "right", .right },
        .{ "up-left", .up_left },       .{ "up_left", .up_left },
        .{ "left-up", .up_left },       .{ "left_up", .up_left },
        .{ "up-right", .up_right },     .{ "up_right", .up_right },
        .{ "right-up", .up_right },     .{ "right_up", .up_right },
        .{ "down-left", .down_left },   .{ "down_left", .down_left },
        .{ "left-down", .down_left },   .{ "left_down", .down_left },
        .{ "down-right", .down_right }, .{ "down_right", .down_right },
        .{ "right-down", .down_right }, .{ "right_down", .down_right },
    });
};

pub const BarScreenPosition = enum {
    top,
    bottom,

    pub const string_map = std.StaticStringMap(BarScreenPosition).initComptime(.{
        .{ "top", .top },
        .{ "bottom", .bottom },
    });
};

pub const BarSegmentAnchor = enum { left, center, right };

pub const BarLayout = struct {
    position: BarSegmentAnchor,
    segments: std.ArrayList([]const u8),

    pub inline fn deinit(self: *BarLayout, allocator: std.mem.Allocator) void {
        for (self.segments.items) |s| allocator.free(s);
        self.segments.deinit(allocator);
    }
};

pub const SegmentProps = struct {
    underline: bool = false,
    bold: bool = false,
    italic: bool = false,
    // Absolute text size from `size=N`; null = configured font size.
    size: ?u16 = null,

    pub fn isDefault(self: SegmentProps) bool {
        return std.meta.eql(self, .{});
    }

    pub fn mergedFlags(self: SegmentProps, overlay: SegmentProps) SegmentProps {
        var out = self;
        const info = @typeInfo(SegmentProps).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            if (T != bool) continue;
            @field(out, name) = @field(out, name) or @field(overlay, name);
        }
        return out;
    }

    pub fn setFlag(self: *SegmentProps, name: []const u8, value: bool) bool {
        const info = @typeInfo(SegmentProps).@"struct";
        inline for (info.field_names, info.field_types) |field_name, T| {
            if (T != bool) continue;
            if (std.mem.eql(u8, name, field_name)) {
                @field(self, field_name) = value;
                return true;
            }
        }
        return false;
    }

    pub fn styleBits(self: SegmentProps) u8 {
        var bits: u8 = 0;
        var shift: u8 = 0;
        const info = @typeInfo(SegmentProps).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            if (T != bool) continue;
            if (@field(self, name)) bits |= @as(u8, 1) << @intCast(shift);
            shift += 1;
        }
        return bits;
    }
};

pub const seg_workspaces = "workspaces";
pub const seg_workspaces_selected = "workspaces_selected";

pub inline fn freeBarLayouts(
    list: *std.ArrayList(BarLayout),
    allocator: std.mem.Allocator,
    retain_capacity: bool,
) void {
    for (list.items) |*item| item.deinit(allocator);
    if (retain_capacity) list.clearRetainingCapacity() else list.deinit(allocator);
}

// HashMapUnmanaged.deinit leaves `undefined`; reset to `.empty` for reload.
pub fn freeSegmentMap(comptime V: type, map: *std.StringHashMapUnmanaged(V), allocator: std.mem.Allocator) void {
    var it = map.iterator();
    while (it.next()) |e| allocator.free(e.key_ptr.*);
    map.deinit(allocator);
    map.* = .empty;
}

fn freeSegmentMaps(cfg: *Config, allocator: std.mem.Allocator) void {
    freeSegmentMap(types.Color, &cfg.segment_fg, allocator);
    freeSegmentMap(types.Color, &cfg.segment_value_fg, allocator);
    freeSegmentMap(SegmentProps, &cfg.segment_props, allocator);
}

inline fn freeOwnedStrings(self: *Config, allocator: std.mem.Allocator) void {
    const info = @typeInfo(Config).@"struct";
    inline for (info.field_names, info.field_types) |field_name, T| {
        if (T != ?[]const u8) continue;
        if (@field(self, field_name)) |s| allocator.free(s);
    }
}

pub const Config = struct {
    enabled: bool = true,

    bar_position: BarScreenPosition = .top,
    height: ?types.ScalableValue = null,
    fonts: std.ArrayList([]const u8) = .empty,
    font_size: types.ScalableValue = types.ScalableValue.percentage(10.0),
    spacing: types.ScalableValue = types.ScalableValue.absolute(12.0),

    bg: types.Color = types.default_bar_bg,
    fg: types.Color = types.default_bar_fg,
    selected_bg: types.Color = types.default_bar_selected_bg,
    selected_fg: types.Color = types.default_bar_selected_fg,

    primary_color: types.Color = types.default_accent,
    secondary_color: types.Color = types.default_accent,
    alternative_color: types.Color = types.default_accent,
    text_color: types.Color = types.default_accent,
    title_accent_color: types.Color = types.default_accent,
    title_unfocused_accent: types.Color = types.default_bar_bg,
    title_minimized_accent: types.Color = types.default_accent,

    workspace_icons: std.ArrayList([]const u8) = .empty,
    indicator_size: types.ScalableValue = types.ScalableValue.percentage(30.0),
    workspace_tag_width: types.ScalableValue = types.ScalableValue.percentage(100.0),

    indicator_location: IndicatorLocation = .up_left,
    indicator_padding: f32 = 0.1,
    indicator_focused: ?[]const u8 = null,
    indicator_unfocused: ?[]const u8 = null,
    indicator_color: ?types.Color = null,
    selected_indicator_color: ?types.Color = null,

    clock_format: ?[]const u8 = null,

    volume_format: ?[]const u8 = null,
    volume_muted_format: ?[]const u8 = null,
    brightness_format: ?[]const u8 = null,
    brightness_device: ?[]const u8 = null,

    carousel_enabled: bool = true,
    carousel_speed_px_s: u16 = 125,
    carousel_gap_px: u16 = 48,

    systatus_interval_ms: i64 = 2000,
    volume_read_interval_ms: i64 = 5000,
    max_batched_redraws: u8 = 4,

    run_bg: ?types.Color = null,
    run_fg: ?types.Color = null,
    run_prompt_color: ?types.Color = null,
    run_prompt: ?[]const u8 = null,

    segment_fg: std.StringHashMapUnmanaged(types.Color) = .empty,
    segment_value_fg: std.StringHashMapUnmanaged(types.Color) = .empty,
    segment_props: std.StringHashMapUnmanaged(SegmentProps) = .empty,

    layout: std.ArrayList(BarLayout) = .empty,
    transparency: f32 = 1.0,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        types.freeStrings(&self.workspace_icons, allocator, types.free_storage);
        types.freeStrings(&self.fonts, allocator, types.free_storage);
        freeBarLayouts(&self.layout, allocator, types.free_storage);
        freeSegmentMaps(self, allocator);
        freeOwnedStrings(self, allocator);
    }

    pub inline fn runBg(self: *const Config) types.Color {
        return self.run_bg orelse self.bg;
    }
    pub inline fn runFg(self: *const Config) types.Color {
        return self.run_fg orelse self.fg;
    }
    pub inline fn runPromptColor(self: *const Config) types.Color {
        return self.run_prompt_color orelse self.primary_color;
    }

    pub inline fn segmentFg(self: *const Config, name: []const u8) types.Color {
        return self.segment_fg.get(name) orelse self.fg;
    }

    pub inline fn segmentValueFg(self: *const Config, name: []const u8) types.Color {
        return self.segment_value_fg.get(name) orelse self.segmentFg(name);
    }

    pub inline fn segmentProps(self: *const Config, name: []const u8) SegmentProps {
        return self.segment_props.get(name) orelse .{};
    }

    pub inline fn workspaceIndicatorColor(self: *const Config, is_current: bool) types.Color {
        if (is_current) if (self.selected_indicator_color) |c| return c;
        if (self.indicator_color) |c| return c;
        return self.workspaceTextFg(is_current);
    }

    pub inline fn workspaceTextFg(self: *const Config, is_current: bool) types.Color {
        if (is_current)
            return self.segment_fg.get(seg_workspaces_selected) orelse self.segment_fg.get(seg_workspaces) orelse self.selected_fg;
        return self.segment_fg.get(seg_workspaces) orelse self.fg;
    }

    pub inline fn workspaceIconProps(self: *const Config, is_current: bool) SegmentProps {
        const props = self.segmentProps(seg_workspaces);
        if (!is_current) return props;
        return props.mergedFlags(self.segmentProps(seg_workspaces_selected));
    }

    pub inline fn scaledSegmentPadding(self: *const Config, bar_height: u16) u16 {
        const h: f32 = @floatFromInt(bar_height);
        return scaleToU16((h - scaling.scaleToPixels(self.font_size, h)) / 2.0);
    }

    inline fn scaleValue(sv: types.ScalableValue, bar_height: u16, factor: f32) f32 {
        return scaling.scaleToPixels(sv, @as(f32, @floatFromInt(bar_height)) * factor);
    }

    inline fn scaleToU16(val: f32) u16 {
        return scaling.roundToU16(val, 0.0);
    }

    const spacing_scale_factor: f32 = 5.0;
    pub inline fn scaledSpacing(self: *const Config, bar_height: u16) u16 {
        return scaleToU16(scaleValue(self.spacing, bar_height, spacing_scale_factor));
    }

    inline fn scaledUnit(sv: types.ScalableValue, bar_height: u16) u16 {
        return @max(1, scaleToU16(scaleValue(sv, bar_height, 1.0)));
    }
    pub inline fn scaledIndicatorSize(self: *const Config, bar_height: u16) u16 {
        return scaledUnit(self.indicator_size, bar_height);
    }
    pub inline fn scaledWorkspaceWidth(self: *const Config, bar_height: u16) u16 {
        return scaledUnit(self.workspace_tag_width, bar_height);
    }

    pub inline fn getAlpha16(self: *const Config) u16 {
        return @intFromFloat(@round(std.math.clamp(self.transparency, 0.0, 1.0) * 0xFFFF));
    }

    pub inline fn bgAlpha(self: *const Config) u8 {
        return types.alphaOf(self.bg);
    }

    pub inline fn needsArgb(self: *const Config) bool {
        if (self.getAlpha16() < 0xFFFF) return true;
        if (self.bgAlpha() < 0xFF) return true;
        inline for (.{
            self.selected_bg,
            self.title_accent_color,
            self.title_unfocused_accent,
            self.title_minimized_accent,
        }) |fill| {
            if (types.alphaOf(fill) < 0xFF) return true;
        }
        if (self.run_bg) |fill| {
            if (types.alphaOf(fill) < 0xFF) return true;
        }
        return false;
    }
};

fn barKnob(key: []const u8, target: []const u8, kind: knob.Kind) knob.Knob {
    return knob.knob(&.{knob.place(types.section_bar, key)}, target, kind);
}

fn barBool(key: []const u8) knob.Knob {
    return barKnob(key, key, .b);
}

fn barScalable(key: []const u8, target: []const u8) knob.Knob {
    return barKnob(key, target, .{ .scalable = 0.0 });
}

fn barPlainColor(key: []const u8) knob.Knob {
    return barKnob(key, key, .color);
}

fn barColor(key: []const u8, target: []const u8, sibling: []const u8, copy_when_absent: bool) knob.Knob {
    return .{
        .places = &.{knob.place(types.section_bar_properties, key)},
        .target = target,
        .kind = .{ .color_from = sibling },
        .requires = types.section_bar,
        .copy_when_absent = copy_when_absent,
        .needs = &.{sibling},
    };
}

fn barColorOpt(key: []const u8, target: []const u8, sibling: []const u8) knob.Knob {
    return .{
        .places = &.{knob.place(types.section_bar, key)},
        .target = target,
        .kind = .{ .color_opt = sibling },
        .needs = &.{sibling},
    };
}

pub const knobs = [_]knob.Knob{
    barBool("enabled"),
    barBool("carousel_enabled"),
    barScalable("font_size", "font_size"),
    barScalable("per_segment_padding", "spacing"),
    barScalable("indicator_size", "indicator_size"),
    barScalable("workspace_tag_width", "workspace_tag_width"),
    barKnob("height", "height", .auto_scalable),
    barKnob("position", "bar_position", .{ .enum_read = .{ .T = BarScreenPosition, .ci = true, .warn = true, .default_label = "top" } }),
    barKnob("carousel_speed_px_s", "carousel_speed_px_s", .{ .int = .{ .T = u16, .min = 1, .max = 1000 } }),
    barKnob("carousel_gap_px", "carousel_gap_px", .{ .int = .{ .T = u16, .min = 0, .max = 1000 } }),
    barKnob("systatus_interval_ms", "systatus_interval_ms", .{ .int = .{ .T = i64, .min = 250, .max = 3_600_000 } }),
    barKnob("volume_read_interval_ms", "volume_read_interval_ms", .{ .int = .{ .T = i64, .min = 250, .max = 3_600_000 } }),
    barKnob("max_batched_redraws", "max_batched_redraws", .{ .int = .{ .T = u8, .min = 1, .max = 64 } }),

    // Palette base must precede color_from consumers.
    barPlainColor("bg"),
    barPlainColor("fg"),
    barPlainColor("selected_bg"),
    barPlainColor("selected_fg"),
    barPlainColor(types.palette_primary_color),
    barPlainColor(types.palette_secondary_color),
    barPlainColor(types.palette_alternative_color),
    barPlainColor(types.palette_text_color),

    barKnob("clock_format", "clock_format", .str),
    barKnob("run_prompt", "run_prompt", .str),
    barKnob("volume_format", "volume_format", .str),
    barKnob("volume_muted_format", "volume_muted_format", .str),
    barKnob("brightness_format", "brightness_format", .str),
    barKnob("brightness_device", "brightness_device", .str),
    barKnob("indicator_location", "indicator_location", .{ .enum_read = .{ .T = IndicatorLocation, .ci = true, .warn = true, .default_label = "up-left" } }),
    barKnob("indicator_padding", "indicator_padding", .ratio),
    barKnob("transparency", "transparency", .ratio_strict),
    barColorOpt("indicator_color", "indicator_color", "fg"),
    barColorOpt("selected_indicator_color", "selected_indicator_color", "fg"),

    barColor("title", "title_accent_color", types.palette_primary_color, true),
    barColor("title_unfocused", "title_unfocused_accent", types.palette_secondary_color, true),
    barColor("title_minimized", "title_minimized_accent", types.palette_alternative_color, true),
    barColor("run_bg", "run_bg", "bg", false),
    barColor("run_fg", "run_fg", "fg", false),
    barColor("run_prompt_color", "run_prompt_color", types.palette_primary_color, false),

    // Legacy drun_* aliases for the run segment.
    barKnob("drun_prompt", "run_prompt", .str),
    barColor("drun_bg", "run_bg", "bg", false),
    barColor("drun_fg", "run_fg", "fg", false),
    barColor("drun_prompt_color", "run_prompt_color", types.palette_primary_color, false),
};

const bespoke_fields = [_][]const u8{ "indicator_focused", "indicator_unfocused" };

comptime {
    knob.validateTable(Config, &knobs, &bespoke_fields);
}

pub const sections = &[_][]const u8{
    types.section_bar,
    types.section_bar_properties,
    types.section_prefix_bar_layout ++ "left",
    types.section_prefix_bar_layout ++ "center",
    types.section_prefix_bar_layout ++ "right",
    types.section_bar_modules_workspaces,
};

pub const fallback_sections = &[_][]const u8{"bar"};

pub const inert_families = &[_]types.InertFamily{
    .{ .parent = types.section_bar, .child_exact = types.section_bar_properties },
    .{ .parent = types.section_bar, .child_prefix = types.section_prefix_bar_layout },
};

pub fn parse(allocator: std.mem.Allocator, doc: *parser.Document) !Config {
    var cfg: Config = .{};
    errdefer cfg.deinit(allocator);
    try knob.applyAll(Config, doc, allocator, &cfg, &knobs);
    if (doc.getSection(types.section_bar) == null) {
        try padWorkspaceIcons(allocator, doc, &cfg);
        try initDefaultBarLayout(allocator, &cfg);
    } else {
        try parseBar(allocator, doc, &cfg);
    }
    try applyBarProperties(allocator, doc, &cfg);
    return cfg;
}

pub fn validate(cfg: *const Config) !void {
    if (cfg.font_size.is_percentage) {
        if (scaling.asRatio(cfg.font_size) == 0.0)
            log.warn("bar.font_size is 0%; the bar will have no readable text", .{});
    } else if (cfg.font_size.value == 0.0) {
        log.warn("bar.font_size is {d}px; the bar will have no readable text", .{cfg.font_size.value});
    }
}

pub fn applyBarProperties(
    allocator: std.mem.Allocator,
    doc: *parser.Document,
    cfg: *Config,
) !void {
    freeSegmentMaps(cfg, allocator);
    if (doc.getSection(types.section_bar) == null) return;
    const sec = doc.getSection(types.section_bar_properties) orelse return;
    var it = sec.orderedIterator();
    while (it.next()) |pair| {
        if (isBarPropertiesKnobKey(pair.key)) continue;
        const is_value = std.mem.endsWith(u8, pair.key, "_value");
        const seg_key = if (is_value) pair.key[0 .. pair.key.len - "_value".len] else pair.key;
        try applySegmentEntry(allocator, cfg, pair.key, seg_key, is_value, pair.value, &doc.palette);
    }
}

fn isBarPropertiesKnobKey(key: []const u8) bool {
    inline for (knobs) |k| {
        for (k.places) |pl| {
            if (std.mem.eql(u8, pl.section, types.section_bar_properties) and
                std.mem.eql(u8, pl.key, key)) return true;
        }
    }
    return false;
}

fn boolFromEqualsToken(token: []const u8) ?struct { name: []const u8, value: bool } {
    const eq = std.mem.indexOfScalar(u8, token, '=') orelse return null;
    const name = token[0..eq];
    const raw = token[eq + 1 ..];
    if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "1"))
        return .{ .name = name, .value = true };
    if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "0"))
        return .{ .name = name, .value = false };
    return null;
}

const StyleApply = struct { applied: bool, consumed_next: bool = false };

fn applyStyleToken(props: *SegmentProps, token: []const u8, next: ?parser.Value) StyleApply {
    if (std.mem.indexOfScalar(u8, token, '=')) |eq| {
        if (std.mem.eql(u8, token[0..eq], "size")) {
            const n = std.fmt.parseInt(u16, token[eq + 1 ..], 10) catch 0;
            if (n >= 1 and n <= 255) {
                props.size = n;
                return .{ .applied = true };
            }
        }
    }
    if (boolFromEqualsToken(token)) |eq| {
        return .{ .applied = props.setFlag(eq.name, eq.value) };
    }
    var value = true;
    var consumed_next = false;
    if (next) |n| {
        if (n.asScalar(bool)) |b| {
            value = b;
            consumed_next = true;
        } else if (n.asScalar(i64)) |iv| {
            if (iv == 0 or iv == 1) {
                value = iv == 1;
                consumed_next = true;
            }
        }
    }
    const applied = props.setFlag(token, value);
    return .{ .applied = applied, .consumed_next = applied and consumed_next };
}

fn firstColorInItems(
    items: []const parser.Value,
    palette: *const std.StringHashMap(types.Color),
) ?struct { color: types.Color, consumed: usize } {
    for (items, 0..) |item, i| {
        if (color.colorFromValue(item)) |c| return .{ .color = c, .consumed = i };
        if (item.asScalar([]const u8)) |s| {
            if (palette.get(s)) |c| return .{ .color = c, .consumed = i };
        }
    }
    return null;
}

fn putSegmentEntry(
    comptime V: type,
    allocator: std.mem.Allocator,
    map: *std.StringHashMapUnmanaged(V),
    seg_key: []const u8,
    item: V,
) !void {
    if (map.getPtr(seg_key)) |slot| {
        slot.* = item;
        return;
    }
    const k = try allocator.dupe(u8, seg_key);
    errdefer allocator.free(k);
    try map.put(allocator, k, item);
}

inline fn segmentColorMap(cfg: *Config, is_value: bool) *std.StringHashMapUnmanaged(types.Color) {
    return if (is_value) &cfg.segment_value_fg else &cfg.segment_fg;
}

fn applySegmentEntry(
    allocator: std.mem.Allocator,
    cfg: *Config,
    key: []const u8,
    seg_key: []const u8,
    is_value: bool,
    raw: parser.Value,
    palette: *const std.StringHashMap(types.Color),
) !void {
    if (raw != .array) {
        if (raw == .string) {
            const s = raw.asScalar([]const u8).?;
            var props = SegmentProps{};
            if (!is_value and applyStyleToken(&props, s, null).applied) {
                if (!props.isDefault()) {
                    try putSegmentEntry(SegmentProps, allocator, &cfg.segment_props, seg_key, props);
                }
                return;
            }
        }
        const map = segmentColorMap(cfg, is_value);
        const c = color.getColorFromValue(key, raw, cfg.fg, palette);
        try putSegmentEntry(types.Color, allocator, map, seg_key, c);
        return;
    }

    const items = raw.asArray().?;
    const cmap = segmentColorMap(cfg, is_value);
    // A whole-array color-mix resolves as a unit before per-item token scanning.
    if (color.resolveColorExpr(raw, palette)) |mix| {
        try putSegmentEntry(types.Color, allocator, cmap, seg_key, mix);
        return;
    }

    var props = SegmentProps{};
    const found = firstColorInItems(items, palette);
    if (!is_value) {
        var i: usize = 0;
        while (i < items.len) {
            if (found) |f| if (i == f.consumed) {
                i += 1;
                continue;
            };
            const token = items[i].asScalar([]const u8) orelse {
                log.warn("Invalid token for '{s}': expected a color or underline/bold/italic flag, skipping", .{key});
                i += 1;
                continue;
            };
            const next = if (i + 1 < items.len) items[i + 1] else null;
            const applied = applyStyleToken(&props, token, next);
            if (applied.applied) {
                if (applied.consumed_next) i += 1;
            } else {
                log.warn("Invalid style for '{s}': '{s}' is not underline/bold/italic, skipping", .{ key, token });
            }
            i += 1;
        }
    }

    if (found) |f| {
        try putSegmentEntry(types.Color, allocator, cmap, seg_key, f.color);
    } else if (is_value) {
        const c = color.getColorFromValue(key, raw, cfg.fg, palette);
        try putSegmentEntry(types.Color, allocator, cmap, seg_key, c);
    }

    if (!is_value and !props.isDefault()) {
        try putSegmentEntry(SegmentProps, allocator, &cfg.segment_props, seg_key, props);
    }
}

const BarAnchorInfo = struct {
    name: []const u8,
    position: BarSegmentAnchor,
    default_seg: []const u8,
};

const bar_anchors = [_]BarAnchorInfo{
    .{ .name = "left", .position = .left, .default_seg = "workspaces" },
    .{ .name = "center", .position = .center, .default_seg = "title" },
    .{ .name = "right", .position = .right, .default_seg = "clock" },
};

pub fn initDefaultBarLayout(allocator: std.mem.Allocator, cfg: *Config) !void {
    for (bar_anchors) |a| {
        var layout = BarLayout{ .position = a.position, .segments = .empty };
        errdefer layout.deinit(allocator);
        try appendDupedString(allocator, &layout.segments, a.default_seg);
        try cfg.layout.append(allocator, layout);
    }
}

fn appendOwnedString(
    allocator: std.mem.Allocator,
    dst: *std.ArrayList([]const u8),
    owned: []u8,
) !void {
    dst.append(allocator, owned) catch |err| {
        allocator.free(owned);
        return err;
    };
}

fn appendDupedString(
    allocator: std.mem.Allocator,
    dst: *std.ArrayList([]const u8),
    text: []const u8,
) !void {
    try appendOwnedString(allocator, dst, try allocator.dupe(u8, text));
}

fn appendDupedStrings(
    comptime warn: bool,
    comptime ints_as_numbers: bool,
    allocator: std.mem.Allocator,
    items: []const parser.Value,
    dst: *std.ArrayList([]const u8),
) !void {
    var skipped = false;
    for (items) |item| {
        if (item.asScalar([]const u8)) |s| {
            try appendDupedString(allocator, dst, s);
            continue;
        }
        if (comptime ints_as_numbers) {
            if (item.asScalar(i64)) |n| {
                try appendOwnedString(allocator, dst, try dupeNum(allocator, n));
                continue;
            }
        }
        skipped = true;
    }
    if (warn and skipped)
        log.warn("Non-string entry in bar segment list, skipping", .{});
}

pub fn parseBar(allocator: std.mem.Allocator, doc: *parser.Document, cfg: *Config) !void {
    const section = doc.getSection(types.section_bar) orelse return;
    if (section.getAsOrWarn([]const parser.Value, "fonts")) |arr| {
        types.freeStrings(&cfg.fonts, allocator, types.keep_capacity);
        try appendDupedStrings(false, false, allocator, arr, &cfg.fonts);
        log.info("Loaded {} fonts for bar", .{cfg.fonts.items.len});
    }
    // If only one indicator glyph is set, the other mirrors it.
    const raw_focused = section.getAs([]const u8, "indicator_focused");
    const raw_unfocused = section.getAs([]const u8, "indicator_unfocused");
    const focused_val = raw_focused orelse raw_unfocused;
    const unfocused_val = raw_unfocused orelse raw_focused;
    if (focused_val) |v| try knob.assignStr(allocator, &cfg.indicator_focused, v);
    if (unfocused_val) |v| try knob.assignStr(allocator, &cfg.indicator_unfocused, v);

    types.freeStrings(&cfg.workspace_icons, allocator, types.keep_capacity);
    if (section.getAs([]const parser.Value, "icons")) |arr| {
        try appendDupedStrings(false, true, allocator, arr, &cfg.workspace_icons);
    } else if (section.getAsOrWarn([]const u8, "icons")) |str| {
        for (str) |ch| {
            try appendDupedString(allocator, &cfg.workspace_icons, &[_]u8{ch});
        }
    }
    try padWorkspaceIcons(allocator, doc, cfg);
    try parseBarLayout(allocator, doc, cfg);
}

fn workspaceCountFromDoc(doc: *parser.Document) u8 {
    inline for (.{ types.section_bar_modules_workspaces, types.section_workspaces }) |sec_name| {
        if (doc.getSection(sec_name)) |sec| {
            if (sec.getAs(i64, "count")) |n| {
                if (n >= 1 and n <= model.max_workspaces) return @intCast(n);
            }
        }
    }
    return types.default_workspace_count;
}

pub fn padWorkspaceIcons(allocator: std.mem.Allocator, doc: *parser.Document, cfg: *Config) !void {
    const count = workspaceCountFromDoc(doc);
    while (cfg.workspace_icons.items.len < count) {
        try appendOwnedString(allocator, &cfg.workspace_icons, try dupeNum(allocator, cfg.workspace_icons.items.len + 1));
    }
}

fn dupeNum(allocator: std.mem.Allocator, n: anytype) ![]u8 {
    return std.fmt.allocPrint(allocator, "{}", .{n});
}

fn parseBarLayout(allocator: std.mem.Allocator, doc: *parser.Document, cfg: *Config) !void {
    freeBarLayouts(&cfg.layout, allocator, types.keep_capacity);
    const max_anchor_name_len = comptime blk: {
        var longest: usize = 0;
        for (bar_anchors) |a| longest = @max(longest, a.name.len);
        break :blk longest;
    };
    var section_buf: [types.section_prefix_bar_layout.len + max_anchor_name_len]u8 = undefined;
    for (bar_anchors) |a| {
        const layout_section = doc.getSection(std.fmt.bufPrint(&section_buf, "{s}{s}", .{ types.section_prefix_bar_layout, a.name }) catch unreachable) orelse continue;
        var bar_layout = BarLayout{ .position = a.position, .segments = .empty };
        errdefer bar_layout.deinit(allocator);
        if (layout_section.getAs([]const parser.Value, "segments")) |seg_arr| {
            try rejectUnknownSegments(layout_section, a.name, seg_arr);
            try appendDupedStrings(true, false, allocator, seg_arr, &bar_layout.segments);
        }
        if (bar_layout.segments.items.len > 0) try cfg.layout.append(allocator, bar_layout) else bar_layout.deinit(allocator);
    }
    rejectDuplicateSegments(allocator, cfg);

    if (cfg.layout.items.len == 0) try initDefaultBarLayout(allocator, cfg);
}

fn segmentsSource(section: *parser.Section) struct { file: []const u8, line: usize } {
    for (section.entries.items) |e| {
        if (std.mem.eql(u8, e.key, "segments"))
            return .{ .file = if (e.file.len == 0) "<input>" else e.file, .line = e.line };
    }
    return .{ .file = "<input>", .line = 0 };
}

fn rejectUnknownSegments(
    section: *parser.Section,
    anchor: []const u8,
    seg_arr: []const parser.Value,
) error{InvalidConfig}!void {
    if (comptime !build_options.has_bar) return;
    if (comptime !segmod.hasRegisteredSegments()) return;
    const src = segmentsSource(section);
    // The embedded fallback must never reject its own boot floor.
    if (std.mem.eql(u8, src.file, types.embedded_fallback_label)) return;
    var bad = false;
    for (seg_arr) |v| {
        const name = v.asScalar([]const u8) orelse continue;
        const id = segmod.segId(name) orelse {
            log.err(
                "Bar: segment '{s}' in [bar.layout.{s}] is not registered in this build ({s}:{d}); rejecting the config (check the spelling, or whether this build includes the segment's module)",
                .{ name, anchor, src.file, src.line },
            );
            bad = true;
            continue;
        };
        if (segmod.segmentAt(id).overlay != null) {
            log.err(
                "Bar: segment '{s}' in [bar.layout.{s}] is an overlay-only provider and has no measurable layout slot ({s}:{d}); rejecting the config (it activates as a runtime overlay on its host segment)",
                .{ name, anchor, src.file, src.line },
            );
            bad = true;
        }
    }
    if (bad) return error.InvalidConfig;
}

fn rejectDuplicateSegments(allocator: std.mem.Allocator, cfg: *Config) void {
    for (cfg.layout.items, 0..) |*lay, ri| {
        var keep: usize = 0;
        for (lay.segments.items) |name| {
            var dup = false;
            rows: for (cfg.layout.items[0..ri]) |prior_row| {
                for (prior_row.segments.items) |prior| {
                    if (std.mem.eql(u8, prior, name)) {
                        dup = true;
                        break :rows;
                    }
                }
            }
            if (!dup) {
                for (lay.segments.items[0..keep]) |prior| {
                    if (std.mem.eql(u8, prior, name)) {
                        dup = true;
                        break;
                    }
                }
            }
            if (dup) {
                log.warn(
                    "Bar: segment '{s}' is listed more than once; keeping only its first occurrence",
                    .{name},
                );
                allocator.free(name);
                continue;
            }
            lay.segments.items[keep] = name;
            keep += 1;
        }
        lay.segments.shrinkRetainingCapacity(keep);
    }
}
