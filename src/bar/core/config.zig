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

const config_types = @import("bar.config_types");

pub const IndicatorLocation = config_types.IndicatorLocation;
pub const BarScreenPosition = config_types.BarScreenPosition;
pub const BarSegmentAnchor = config_types.BarSegmentAnchor;
pub const BarLayout = config_types.BarLayout;
pub const SegmentProps = config_types.SegmentProps;
pub const seg_workspaces = config_types.seg_workspaces;
pub const seg_workspaces_selected = config_types.seg_workspaces_selected;
pub const freeBarLayouts = config_types.freeBarLayouts;
pub const freeSegmentMap = config_types.freeSegmentMap;
pub const Config = config_types.Config;
const freeSegmentMaps = config_types.freeSegmentMaps;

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
    return .{ .places = &.{knob.place(types.section_bar_properties, key)}, .target = target, .kind = .{ .color_from = sibling }, .requires = types.section_bar, .copy_when_absent = copy_when_absent, .needs = &.{sibling} };
}
fn barColorOpt(key: []const u8, target: []const u8, sibling: []const u8) knob.Knob {
    return .{ .places = &.{knob.place(types.section_bar, key)}, .target = target, .kind = .{ .color_opt = sibling }, .needs = &.{sibling} };
}

pub const knobs = [_]knob.Knob{
    barBool("enabled"),                                                                                               barBool("carousel_enabled"),
    barScalable("font_size", "font_size"),                                                                            barScalable("per_segment_padding", "spacing"),
    barScalable("indicator_size", "indicator_size"),                                                                  barScalable("workspace_tag_width", "workspace_tag_width"),
    barKnob("height", "height", .auto_scalable),                                                                      barKnob("position", "bar_position", .{ .enum_read = .{ .T = BarScreenPosition, .ci = true, .warn = true, .default_label = "top" } }),
    barKnob("carousel_speed_px_s", "carousel_speed_px_s", .{ .int = .{ .T = u16, .min = 1, .max = 1000 } }),          barKnob("carousel_gap_px", "carousel_gap_px", .{ .int = .{ .T = u16, .min = 0, .max = 1000 } }),
    barKnob("systatus_interval_ms", "systatus_interval_ms", .{ .int = .{ .T = i64, .min = 250, .max = 3_600_000 } }), barKnob("volume_read_interval_ms", "volume_read_interval_ms", .{ .int = .{ .T = i64, .min = 250, .max = 3_600_000 } }),
    barKnob("max_batched_redraws", "max_batched_redraws", .{ .int = .{ .T = u8, .min = 1, .max = 64 } }),

    // Palette base must precede color_from consumers.
                barPlainColor("bg"),
    barPlainColor("fg"),                                                                                              barPlainColor("selected_bg"),
    barPlainColor("selected_fg"),                                                                                     barPlainColor(types.palette_primary_color),
    barPlainColor(types.palette_secondary_color),                                                                     barPlainColor(types.palette_alternative_color),
    barPlainColor(types.palette_text_color),                                                                          barKnob("clock_format", "clock_format", .str),
    barKnob("run_prompt", "run_prompt", .str),                                                                        barKnob("volume_format", "volume_format", .str),
    barKnob("volume_muted_format", "volume_muted_format", .str),                                                      barKnob("brightness_format", "brightness_format", .str),
    barKnob("brightness_device", "brightness_device", .str),                                                          barKnob("indicator_location", "indicator_location", .{ .enum_read = .{ .T = IndicatorLocation, .ci = true, .warn = true, .default_label = "up-left" } }),
    barKnob("indicator_padding", "indicator_padding", .ratio),                                                        barKnob("transparency", "transparency", .ratio_strict),
    barColorOpt("indicator_color", "indicator_color", "fg"),                                                          barColorOpt("selected_indicator_color", "selected_indicator_color", "fg"),

    barColor("title", "title_accent_color", types.palette_primary_color, true),                                       barColor("title_unfocused", "title_unfocused_accent", types.palette_secondary_color, true),
    barColor("title_minimized", "title_minimized_accent", types.palette_alternative_color, true),                     barColor("run_bg", "run_bg", "bg", false),
    barColor("run_fg", "run_fg", "fg", false),                                                                        barColor("run_prompt_color", "run_prompt_color", types.palette_primary_color, false),

    // Legacy drun_* aliases for the run segment.
    barKnob("drun_prompt", "run_prompt", .str),                                                                       barColor("drun_bg", "run_bg", "bg", false),
    barColor("drun_fg", "run_fg", "fg", false),                                                                       barColor("drun_prompt_color", "run_prompt_color", types.palette_primary_color, false),
};

const bespoke_fields = [_][]const u8{ "indicator_focused", "indicator_unfocused" };
comptime {
    knob.validateTable(Config, &knobs, &bespoke_fields);
}

pub const sections = &[_][]const u8{ types.section_bar, types.section_bar_properties, types.section_prefix_bar_layout ++ "left", types.section_prefix_bar_layout ++ "center", types.section_prefix_bar_layout ++ "right", types.section_bar_modules_workspaces };
pub const inert_families = &[_]types.InertFamily{ .{ .parent = types.section_bar, .child_exact = types.section_bar_properties }, .{ .parent = types.section_bar, .child_prefix = types.section_prefix_bar_layout } };

pub fn parse(allocator: std.mem.Allocator, doc: *parser.Document) !Config {
    var cfg: Config = .{};
    errdefer cfg.deinit(allocator);
    try knob.applyAll(Config, doc, allocator, &cfg, &knobs);
    if (doc.getSection(types.section_bar) == null) {
        try padWorkspaceIcons(allocator, doc, &cfg);
        try initDefaultBarLayout(allocator, &cfg);
    } else try parseBar(allocator, doc, &cfg);
    try applyBarProperties(allocator, doc, &cfg);
    return cfg;
}

pub fn validate(cfg: *const Config) !void {
    if (cfg.font_size.is_percentage) {
        if (scaling.asRatio(cfg.font_size) == 0.0) log.warn("bar.font_size is 0%; the bar will have no readable text", .{});
    } else if (cfg.font_size.value == 0.0) log.warn("bar.font_size is {d}px; the bar will have no readable text", .{cfg.font_size.value});
}

pub fn applyBarProperties(allocator: std.mem.Allocator, doc: *parser.Document, cfg: *Config) !void {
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
    inline for (knobs) |k| for (k.places) |pl| {
        if (std.mem.eql(u8, pl.section, types.section_bar_properties) and std.mem.eql(u8, pl.key, key)) return true;
    };
    return false;
}

fn boolFromEqualsToken(token: []const u8) ?struct { name: []const u8, value: bool } {
    const eq = std.mem.indexOfScalar(u8, token, '=') orelse return null;
    const name = token[0..eq];
    const raw = token[eq + 1 ..];
    if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "1")) return .{ .name = name, .value = true };
    if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "0")) return .{ .name = name, .value = false };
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
    if (boolFromEqualsToken(token)) |eq| return .{ .applied = props.setFlag(eq.name, eq.value) };
    var value = true;
    var consumed_next = false;
    if (next) |n| {
        if (n.asScalar(bool)) |b| {
            value = b;
            consumed_next = true;
        } else if (n.asScalar(i64)) |iv| if (iv == 0 or iv == 1) {
            value = iv == 1;
            consumed_next = true;
        };
    }
    const applied = props.setFlag(token, value);
    return .{ .applied = applied, .consumed_next = applied and consumed_next };
}

fn firstColorInItems(items: []const parser.Value, palette: *const std.StringHashMap(types.Color)) ?struct { color: types.Color, consumed: usize } {
    for (items, 0..) |item, i| {
        if (color.colorFromValue(item)) |c| return .{ .color = c, .consumed = i };
        if (item.asScalar([]const u8)) |s| if (palette.get(s)) |c| return .{ .color = c, .consumed = i };
    }
    return null;
}

fn putSegmentEntry(comptime V: type, allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged(V), seg_key: []const u8, item: V) !void {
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

fn applySegmentEntry(allocator: std.mem.Allocator, cfg: *Config, key: []const u8, seg_key: []const u8, is_value: bool, raw: parser.Value, palette: *const std.StringHashMap(types.Color)) !void {
    const cmap = segmentColorMap(cfg, is_value);
    if (raw != .array) {
        if (raw == .string) {
            const s = raw.asScalar([]const u8).?;
            var props = SegmentProps{};
            if (!is_value and applyStyleToken(&props, s, null).applied) {
                if (!props.isDefault()) try putSegmentEntry(SegmentProps, allocator, &cfg.segment_props, seg_key, props);
                return;
            }
        }
        return putSegmentEntry(types.Color, allocator, cmap, seg_key, color.getColorFromValue(key, raw, cfg.fg, palette));
    }

    const items = raw.asArray().?;
    // A whole-array color-mix resolves as a unit before per-item token scanning.
    if (color.resolveColorExpr(raw, palette)) |mix| return putSegmentEntry(types.Color, allocator, cmap, seg_key, mix);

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
            } else log.warn("Invalid style for '{s}': '{s}' is not underline/bold/italic, skipping", .{ key, token });
            i += 1;
        }
    }

    if (found) |f| {
        try putSegmentEntry(types.Color, allocator, cmap, seg_key, f.color);
    } else if (is_value) {
        try putSegmentEntry(types.Color, allocator, cmap, seg_key, color.getColorFromValue(key, raw, cfg.fg, palette));
    }
    if (!is_value and !props.isDefault()) try putSegmentEntry(SegmentProps, allocator, &cfg.segment_props, seg_key, props);
}

const BarAnchorInfo = struct { name: []const u8, position: BarSegmentAnchor, default_seg: []const u8 };
const bar_anchors = [_]BarAnchorInfo{ .{ .name = "left", .position = .left, .default_seg = "workspaces" }, .{ .name = "center", .position = .center, .default_seg = "title" }, .{ .name = "right", .position = .right, .default_seg = "clock" } };

pub fn initDefaultBarLayout(allocator: std.mem.Allocator, cfg: *Config) !void {
    for (bar_anchors) |a| {
        var layout = BarLayout{ .position = a.position, .segments = .empty };
        errdefer layout.deinit(allocator);
        try appendDupedString(allocator, &layout.segments, a.default_seg);
        try cfg.layout.append(allocator, layout);
    }
}

fn appendOwnedString(allocator: std.mem.Allocator, dst: *std.ArrayList([]const u8), owned: []u8) !void {
    dst.append(allocator, owned) catch |err| {
        allocator.free(owned);
        return err;
    };
}
fn appendDupedString(allocator: std.mem.Allocator, dst: *std.ArrayList([]const u8), text: []const u8) !void {
    try appendOwnedString(allocator, dst, try allocator.dupe(u8, text));
}

fn appendDupedStrings(comptime warn: bool, comptime ints_as_numbers: bool, allocator: std.mem.Allocator, items: []const parser.Value, dst: *std.ArrayList([]const u8)) !void {
    var skipped = false;
    for (items) |item| {
        if (item.asScalar([]const u8)) |s| {
            try appendDupedString(allocator, dst, s);
            continue;
        }
        if (comptime ints_as_numbers) if (item.asScalar(i64)) |n| {
            try appendOwnedString(allocator, dst, try dupeNum(allocator, n));
            continue;
        };
        skipped = true;
    }
    if (warn and skipped) log.warn("Non-string entry in bar segment list, skipping", .{});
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
    if (raw_focused orelse raw_unfocused) |v| try knob.assignStr(allocator, &cfg.indicator_focused, v);
    if (raw_unfocused orelse raw_focused) |v| try knob.assignStr(allocator, &cfg.indicator_unfocused, v);

    types.freeStrings(&cfg.workspace_icons, allocator, types.keep_capacity);
    if (section.getAs([]const parser.Value, "icons")) |arr| {
        try appendDupedStrings(false, true, allocator, arr, &cfg.workspace_icons);
    } else if (section.getAsOrWarn([]const u8, "icons")) |str| for (str) |ch| try appendDupedString(allocator, &cfg.workspace_icons, &[_]u8{ch});
    try padWorkspaceIcons(allocator, doc, cfg);
    try parseBarLayout(allocator, doc, cfg);
}

fn workspaceCountFromDoc(doc: *parser.Document) u8 {
    inline for (.{ types.section_bar_modules_workspaces, types.section_workspaces }) |sec_name| {
        if (doc.getSection(sec_name)) |sec| if (sec.getAs(i64, "count")) |n| {
            if (n >= 1 and n <= model.max_workspaces) return @intCast(n);
        };
    }
    return types.default_workspace_count;
}

pub fn padWorkspaceIcons(allocator: std.mem.Allocator, doc: *parser.Document, cfg: *Config) !void {
    const count = workspaceCountFromDoc(doc);
    while (cfg.workspace_icons.items.len < count)
        try appendOwnedString(allocator, &cfg.workspace_icons, try dupeNum(allocator, cfg.workspace_icons.items.len + 1));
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
        const layout_section = doc.getSection(try std.fmt.bufPrint(&section_buf, "{s}{s}", .{ types.section_prefix_bar_layout, a.name })) orelse continue;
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
    for (section.entries.items) |e| if (std.mem.eql(u8, e.key, "segments"))
        return .{ .file = if (e.file.len == 0) "<input>" else e.file, .line = e.line };
    return .{ .file = "<input>", .line = 0 };
}

fn rejectUnknownSegments(section: *parser.Section, anchor: []const u8, seg_arr: []const parser.Value) error{InvalidConfig}!void {
    if (comptime !build_options.has_bar) return;
    if (comptime !segmod.hasRegisteredSegments()) return;
    const src = segmentsSource(section);
    // The embedded fallback must never reject its own boot floor.
    if (std.mem.eql(u8, src.file, types.embedded_fallback_label)) return;
    var bad = false;
    for (seg_arr) |v| {
        const name = v.asScalar([]const u8) orelse continue;
        const id = segmod.segId(name) orelse {
            log.err("Bar: segment '{s}' in [bar.layout.{s}] is not registered in this build ({s}:{d}); rejecting the config (check the spelling, or whether this build includes the segment's module)", .{ name, anchor, src.file, src.line });
            bad = true;
            continue;
        };
        if (segmod.segmentAt(id).overlay != null) {
            log.err("Bar: segment '{s}' in [bar.layout.{s}] is an overlay-only provider and has no measurable layout slot ({s}:{d}); rejecting the config (it activates as a runtime overlay on its host segment)", .{ name, anchor, src.file, src.line });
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
            rows: for (cfg.layout.items[0..ri]) |prior_row| for (prior_row.segments.items) |prior| {
                if (std.mem.eql(u8, prior, name)) {
                    dup = true;
                    break :rows;
                }
            };
            if (!dup) for (lay.segments.items[0..keep]) |prior| if (std.mem.eql(u8, prior, name)) {
                dup = true;
                break;
            };
            if (dup) {
                log.warn("Bar: segment '{s}' is listed more than once; keeping only its first occurrence", .{name});
                allocator.free(name);
                continue;
            }
            lay.segments.items[keep] = name;
            keep += 1;
        }
        lay.segments.shrinkRetainingCapacity(keep);
    }
}
