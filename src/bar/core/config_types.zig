//! Bar config data types and config-owned styling helpers.

const std = @import("std");
const scaling = @import("scaling");
const types = @import("types");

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
        .{ "up", .up },
        .{ "down", .down },
        .{ "left", .left },
        .{ "right", .right },
        .{ "up-left", .up_left },
        .{ "up_left", .up_left },
        .{ "left-up", .up_left },
        .{ "left_up", .up_left },
        .{ "up-right", .up_right },
        .{ "up_right", .up_right },
        .{ "right-up", .up_right },
        .{ "right_up", .up_right },
        .{ "down-left", .down_left },
        .{ "down_left", .down_left },
        .{ "left-down", .down_left },
        .{ "left_down", .down_left },
        .{ "down-right", .down_right },
        .{ "down_right", .down_right },
        .{ "right-down", .down_right },
        .{ "right_down", .down_right },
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

/// Fixed left/center/right layout column vocabulary shared by parsing and
/// segment-name validation.
pub const LayoutAnchor = struct {
    name: []const u8,
    position: BarSegmentAnchor,
    default_seg: []const u8,
};
pub const layout_anchors = [_]LayoutAnchor{
    .{ .name = "left", .position = .left, .default_seg = "workspaces" },
    .{ .name = "center", .position = .center, .default_seg = "title" },
    .{ .name = "right", .position = .right, .default_seg = "clock" },
};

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
            if (T == bool) @field(out, name) = @field(out, name) or @field(overlay, name);
        }
        return out;
    }

    pub fn setFlag(self: *SegmentProps, name: []const u8, value: bool) bool {
        const info = @typeInfo(SegmentProps).@"struct";
        inline for (info.field_names, info.field_types) |field_name, T| {
            if (T == bool and std.mem.eql(u8, name, field_name)) {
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
            if (T == bool) {
                if (@field(self, name)) bits |= @as(u8, 1) << @intCast(shift);
                shift += 1;
            }
        }
        return bits;
    }
};

pub const seg_workspaces = "workspaces";
pub const seg_workspaces_selected = "workspaces_selected";

pub inline fn freeBarLayouts(list: *std.ArrayList(BarLayout), allocator: std.mem.Allocator, retain_capacity: bool) void {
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

pub fn freeSegmentMaps(cfg: *Config, allocator: std.mem.Allocator) void {
    freeSegmentMap(types.Color, &cfg.segment_fg, allocator);
    freeSegmentMap(types.Color, &cfg.segment_value_fg, allocator);
    freeSegmentMap(SegmentProps, &cfg.segment_props, allocator);
}

/// Frees an allocator-owned optional string and clears the field so repeated
/// cleanup cannot free it twice.
inline fn freeOptionalString(field: *?[]const u8, allocator: std.mem.Allocator) void {
    if (field.*) |s| allocator.free(s);
    field.* = null;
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
        // Explicit ownership groups: adding an owned field requires adding it
        // to exactly one group below.
        types.freeStrings(&self.workspace_icons, allocator, types.free_storage);
        types.freeStrings(&self.fonts, allocator, types.free_storage);
        freeBarLayouts(&self.layout, allocator, types.free_storage);
        freeSegmentMaps(self, allocator);

        // Optional strings duped by config parsing (and legacy aliases such as
        // `drun_prompt`, which map onto the same fields).
        freeOptionalString(&self.indicator_focused, allocator);
        freeOptionalString(&self.indicator_unfocused, allocator);
        freeOptionalString(&self.clock_format, allocator);
        freeOptionalString(&self.volume_format, allocator);
        freeOptionalString(&self.volume_muted_format, allocator);
        freeOptionalString(&self.brightness_format, allocator);
        freeOptionalString(&self.brightness_device, allocator);
        freeOptionalString(&self.run_prompt, allocator);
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
        return self.indicator_color orelse self.workspaceTextFg(is_current);
    }

    pub inline fn workspaceTextFg(self: *const Config, is_current: bool) types.Color {
        if (is_current)
            return self.segment_fg.get(seg_workspaces_selected) orelse self.segment_fg.get(seg_workspaces) orelse self.selected_fg;
        return self.segment_fg.get(seg_workspaces) orelse self.fg;
    }

    pub inline fn workspaceIconProps(self: *const Config, is_current: bool) SegmentProps {
        const props = self.segmentProps(seg_workspaces);
        return if (is_current) props.mergedFlags(self.segmentProps(seg_workspaces_selected)) else props;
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
        if (self.getAlpha16() < 0xFFFF or self.bgAlpha() < 0xFF) return true;
        inline for (.{ self.selected_bg, self.title_accent_color, self.title_unfocused_accent, self.title_minimized_accent }) |fill| {
            if (types.alphaOf(fill) < 0xFF) return true;
        }
        return if (self.run_bg) |fill| types.alphaOf(fill) < 0xFF else false;
    }
};
