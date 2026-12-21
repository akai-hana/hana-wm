//! Tiling config fragment: [tiling] subtree, scalar knobs, layouts/variants/counts.

const std = @import("std");
const model = @import("model");
const parser = @import("parser");
const scaling = @import("scaling");
const types = @import("types");
const knob = @import("knob");
const log = std.log.scoped(.tiling_config);
const layout_names = @import("layout_names");

pub const MasterSide = enum {
    left,
    right,

    pub const string_map = std.StaticStringMap(MasterSide).initComptime(.{
        .{ "l", .left },
        .{ "left", .left },
        .{ "r", .right },
        .{ "right", .right },
    });
};

pub const WorkspaceLayoutOverride = struct {
    workspace_idx: model.WorkspaceId,
    layout_idx: u8,
    variant: ?[]const u8,
};

pub const WorkspaceMasterCountOverride = struct {
    workspace_idx: model.WorkspaceId,
    count: u8,
};

pub const Config = struct {
    layouts: std.ArrayList([]const u8) = .empty,
    master_side: MasterSide = .left,
    master_width: types.ScalableValue = types.ScalableValue.percentage(50.0),
    master_count: u8 = 1,
    gap_width: types.ScalableValue = types.ScalableValue.absolute(10.0),
    border_width: types.ScalableValue = types.ScalableValue.absolute(2.0),
    border_focused: types.Color = types.default_focused_border,
    border_unfocused: types.Color = types.default_unfocused_border,
    min_window_dim: u16 = types.default_min_window_dim,

    // Canonical layout name -> variant value-string; both key and value are owned.
    variants: std.StringHashMapUnmanaged([]const u8) = .empty,
    workspace_layout_overrides: std.ArrayList(WorkspaceLayoutOverride) = .empty,
    workspace_master_count_overrides: std.ArrayList(WorkspaceMasterCountOverride) = .empty,
    global_layout: bool = false,

    pub fn masterCountLookup(self: *const Config) [model.max_workspaces]?u8 {
        var lookup: [model.max_workspaces]?u8 = @splat(null);
        for (self.workspace_master_count_overrides.items) |o| {
            if (o.workspace_idx.isValid())
                lookup[o.workspace_idx.index] = o.count;
        }
        return lookup;
    }

    pub fn defaultLayout(self: *const Config) []const u8 {
        return if (self.layouts.items.len > 0) self.layouts.items[0] else types.canon_master_layout;
    }

    pub fn workspaceLayoutLookup(self: *const Config) [model.max_workspaces]?usize {
        var lookup: [model.max_workspaces]?usize = @splat(null);
        for (self.workspace_layout_overrides.items, 0..) |o, oi| {
            if (o.workspace_idx.isValid())
                lookup[o.workspace_idx.index] = oi;
        }
        return lookup;
    }

    fn clearWorkspaceLayoutOverrides(self: *Config, allocator: std.mem.Allocator) void {
        for (self.workspace_layout_overrides.items) |o| {
            if (o.variant) |v| allocator.free(v);
        }
        self.workspace_layout_overrides.clearRetainingCapacity();
    }

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        for (self.layouts.items) |layout| allocator.free(layout);
        self.layouts.deinit(allocator);
        types.freeStringMap(&self.variants, allocator, types.free_storage);
        self.clearWorkspaceLayoutOverrides(allocator);
        self.workspace_layout_overrides.deinit(allocator);
        self.workspace_master_count_overrides.deinit(allocator);
    }
};

fn masterStack(dedicated_key: []const u8, flat_key: []const u8, kind: knob.Kind) knob.Knob {
    return .{
        .places = &.{ knob.place(types.section_tiling_layouts_master_stack, dedicated_key), knob.place(types.section_tiling, flat_key) },
        .target = flat_key,
        .kind = kind,
        .requires = types.section_tiling,
    };
}

pub const knobs = [_]knob.Knob{
    knob.knobGated(&.{knob.place(types.section_tiling, "global_layout")}, "global_layout", .b, types.section_tiling),
    knob.knobGated(&.{knob.place(types.section_tiling, "min_window_dim")}, "min_window_dim", .{ .int = .{ .T = u16, .min = 1 } }, types.section_tiling),

    knob.knob(&.{knob.place(types.section_tiling, "gap_width")}, "gap_width", .{ .scalable = 0.0 }),
    knob.knob(&.{knob.place(types.section_tiling, "border_width")}, "border_width", .{ .scalable = 0.0 }),
    knob.knob(&.{knob.place(types.section_tiling, "border_focused")}, "border_focused", .color),
    knob.knob(&.{knob.place(types.section_tiling, "border_unfocused")}, "border_unfocused", .color),

    masterStack("count", "master_count", .{ .int = .{ .T = u8, .min = 1 } }),
    masterStack("side", "master_side", .{ .enum_read = .{ .T = MasterSide, .ci = true } }),
    masterStack("width", "master_width", .scalable_free),
};

comptime {
    knob.validateTable(Config, &knobs, &.{});
}

pub const sections = &[_][]const u8{
    types.section_tiling,
    types.section_tiling_layouts_master_stack,
    types.section_prefix_tiling_layouts ++ "master_stack",
};

pub const section_prefixes = &[_][]const u8{types.section_prefix_tiling_layouts};

pub const inert_families = &[_]types.InertFamily{.{
    .parent = types.section_tiling,
    .child_prefix = types.section_prefix_tiling,
}};

pub const accumulate_exempt = &[_]types.SectionKey{.{
    .section = types.section_tiling,
    .key = "layouts",
}};

pub const fallback_sections = &[_][]const u8{"tiling"};

pub fn parse(allocator: std.mem.Allocator, doc: *parser.Document) !Config {
    var cfg: Config = .{};
    errdefer cfg.deinit(allocator);
    try seedDefaultLayout(allocator, &cfg, types.canon_master_layout);
    try knob.applyAll(Config, doc, allocator, &cfg, &knobs);
    try parseTilingStructures(allocator, doc, &cfg);
    return cfg;
}

pub fn validate(cfg: *const Config) !void {
    const mw = cfg.master_width;
    if (mw.is_percentage) {
        const mw_ratio: f32 = scaling.asRatio(mw);
        if (mw_ratio < model.min_master_width or mw_ratio > model.max_master_width) {
            log.err("Invalid config: master_width {d:.0}% out of [{d:.0}%, {d:.0}%]", .{
                mw_ratio * 100.0,
                model.min_master_width * 100.0,
                model.max_master_width * 100.0,
            });
            return error.InvalidConfig;
        }
    } else if (mw.value < 0.0) {
        log.err("Invalid config: master_width {d}px must be >= 0", .{mw.value});
        return error.InvalidConfig;
    }
}

fn tryParseWsToken(tok: []const u8, max: usize, comptime fmt: []const u8, args: anytype) ?usize {
    const ws_1based = std.fmt.parseInt(usize, tok, 10) catch {
        log.warn(fmt, args);
        return null;
    };
    if (!types.workspaceInRange(ws_1based, max)) {
        log.warn(fmt, args);
        return null;
    }
    return ws_1based;
}

pub fn seedDefaultLayout(allocator: std.mem.Allocator, cfg: *Config, name: []const u8) !void {
    const copy = try allocator.dupe(u8, name);
    cfg.layouts.append(allocator, copy) catch |err| {
        allocator.free(copy);
        return err;
    };
}

const max_master_count: u8 = 10;

pub fn parseTilingStructures(
    allocator: std.mem.Allocator,
    doc: *parser.Document,
    cfg: *Config,
) !void {
    const section = doc.getSection(types.section_tiling) orelse return;
    types.freeStrings(&cfg.layouts, allocator, types.keep_capacity);
    cfg.clearWorkspaceLayoutOverrides(allocator);
    cfg.workspace_master_count_overrides.clearRetainingCapacity();
    types.freeStringMap(&cfg.variants, allocator, types.keep_capacity);
    if (section.getAsOrWarn([]const parser.Value, "layouts")) |arr| try parseLayoutsArray(allocator, arr, cfg) else {
        const layout_str = section.getAsOrWarn([]const u8, "layout") orelse types.canon_master_layout;
        try seedDefaultLayout(allocator, cfg, layout_names.canonicalLayoutName(layout_str));
    }
    try parseTilingLayoutSubtables(allocator, doc, cfg);
}

const flat_variant_keys = [_]struct { key: []const u8, canon: []const u8 }{
    .{ .key = "master_variant", .canon = types.canon_master_layout },
    .{ .key = "monocle_variant", .canon = "monocle" },
    .{ .key = "grid_variant", .canon = "grid" },
};

fn setTilingVariant(
    allocator: std.mem.Allocator,
    cfg: *Config,
    canon: []const u8,
    value: []const u8,
) !void {
    if (cfg.variants.fetchRemove(canon)) |kv| {
        allocator.free(kv.key);
        allocator.free(kv.value);
    }
    const key = try allocator.dupe(u8, canon);
    errdefer allocator.free(key);
    const val = try allocator.dupe(u8, value);
    errdefer allocator.free(val);
    try cfg.variants.put(allocator, key, val);
}

fn canonicalLayoutSectionName(buf: *[layout_names.max_layout_name]u8, raw: []const u8) ?[]const u8 {
    const lowered = layout_names.normalizeLayoutName(buf, raw) orelse return null;
    return layout_names.canonicalLayoutName(lowered);
}

fn parseTilingLayoutSubtables(
    allocator: std.mem.Allocator,
    doc: *parser.Document,
    cfg: *Config,
) !void {
    if (doc.getSection(types.section_tiling)) |sec| for (flat_variant_keys) |fk|
        if (sec.getAsOrWarn([]const u8, fk.key)) |v| try setTilingVariant(allocator, cfg, fk.canon, v);

    const prefix = types.section_prefix_tiling_layouts;
    const suffix = ".counts";
    var iter = doc.sections.iterator();
    while (iter.next()) |entry| {
        const sec_name = entry.key_ptr.*;
        if (!std.mem.startsWith(u8, sec_name, prefix)) continue;
        const tail = sec_name[prefix.len..];
        var name_buf: [layout_names.max_layout_name]u8 = undefined;
        if (std.mem.endsWith(u8, tail, suffix)) {
            const seg = tail[0 .. tail.len - suffix.len];
            const canon = canonicalLayoutSectionName(&name_buf, seg) orelse {
                log.warn("[tiling.layouts.*]: layout name '{s}' is longer than the {d}-byte limit, skipping", .{ seg, layout_names.max_layout_name });
                continue;
            };
            if (std.mem.eql(u8, canon, types.canon_master_layout)) {
                var inner = entry.value_ptr.orderedIterator();
                while (inner.next()) |p| {
                    if (tryParseWsToken(p.key, model.max_workspaces, "master-stack.counts: invalid workspace key '{s}', skipping", .{p.key})) |ws_1based| {
                        const count_val = p.value.asScalar(i64) orelse {
                            log.warn("master-stack.counts: non-integer count for workspace {}, skipping", .{ws_1based});
                            continue;
                        };
                        if (count_val < 0 or count_val > max_master_count)
                            log.warn("master-stack.counts: count {} for workspace {} out of range [0,{d}], skipping", .{ count_val, ws_1based, max_master_count })
                        else
                            try cfg.workspace_master_count_overrides.append(allocator, .{
                                .workspace_idx = model.WorkspaceId.fromIndex(ws_1based - 1),
                                .count = @intCast(count_val),
                            });
                    }
                }
            }
        } else if (std.mem.indexOfScalar(u8, tail, '.') == null) {
            const canon = canonicalLayoutSectionName(&name_buf, tail) orelse {
                log.warn("[tiling.layouts.*]: layout name '{s}' is longer than the {d}-byte limit, skipping", .{ tail, layout_names.max_layout_name });
                continue;
            };
            if (entry.value_ptr.getAsOrWarn([]const u8, "variants")) |v|
                try setTilingVariant(allocator, cfg, canon, v);
        }
    }
}

fn isWorkspaceList(s: []const u8) bool {
    if (s.len == 0) return false;
    var has_digit = false;
    for (s) |c| {
        if (std.ascii.isDigit(c)) {
            has_digit = true;
            continue;
        }
        if (c != ',' and c != ' ') return false;
    }
    return has_digit;
}

fn parseWorkspaceListInto(
    allocator: std.mem.Allocator,
    ws_str: []const u8,
    layout_name: []const u8,
    layout_idx: u8,
    variant: ?[]const u8,
    overrides: *std.ArrayList(WorkspaceLayoutOverride),
) !void {
    var ws_iter = std.mem.splitScalar(u8, ws_str, ',');
    while (ws_iter.next()) |ws_tok| {
        const trimmed = std.mem.trim(u8, ws_tok, " \t");
        const ws_1based = tryParseWsToken(trimmed, model.max_workspaces, "layouts array: invalid workspace number '{s}' for layout '{s}', skipping", .{ trimmed, layout_name }) orelse continue;
        const variant_copy: ?[]const u8 = if (variant) |v| try allocator.dupe(u8, v) else null;
        errdefer if (variant_copy) |v| allocator.free(v);
        try overrides.append(allocator, .{ .workspace_idx = model.WorkspaceId.fromIndex(ws_1based - 1), .layout_idx = layout_idx, .variant = variant_copy });
    }
}

const max_layouts = model.max_layouts;

fn parseLayoutTrailing(
    allocator: std.mem.Allocator,
    cfg: *Config,
    name_lower: []const u8,
    arr: []const parser.Value,
    i: *usize,
) !?struct { variants: ?[]const u8, ws_list: ?[]const u8 } {
    if (i.* + 1 >= arr.len) return null;
    const peek = arr[i.* + 1].asScalar([]const u8) orelse return null;
    if (isWorkspaceList(peek)) {
        i.* += 1;
        return .{ .variants = null, .ws_list = peek };
    }
    if (layout_names.isLayoutName(peek)) return null;
    try setTilingVariant(allocator, cfg, layout_names.canonicalLayoutName(name_lower), peek);
    i.* += 1;
    if (i.* + 1 < arr.len) {
        if (arr[i.* + 1].asScalar([]const u8)) |peek2| {
            if (isWorkspaceList(peek2)) {
                i.* += 1;
                return .{ .variants = peek, .ws_list = peek2 };
            }
        }
    }
    return .{ .variants = peek, .ws_list = null };
}

fn parseLayoutsArray(
    allocator: std.mem.Allocator,
    arr: []const parser.Value,
    cfg: *Config,
) !void {
    var i: usize = 0;
    while (i < arr.len) : (i += 1) {
        const raw_name = arr[i].asScalar([]const u8) orelse {
            log.warn("layouts array: expected a string at index {}, skipping", .{i});
            continue;
        };
        var name_lower_buf: [layout_names.max_layout_name]u8 = undefined;
        const name_lower = layout_names.normalizeLayoutName(&name_lower_buf, raw_name) orelse {
            log.warn("layouts array: layout name '{s}' at index {} is longer than the {d}-byte limit, skipping", .{ raw_name, i, layout_names.max_layout_name });
            continue;
        };
        // Dedup on the canonical form so "master" and "master-stack" cannot both enter.
        const name_canon = layout_names.canonicalLayoutName(name_lower);
        const is_dup = for (cfg.layouts.items) |existing| {
            if (std.mem.eql(u8, existing, name_canon)) break true;
        } else false;
        if (is_dup) {
            log.warn("layouts array: duplicate layout '{s}' at index {}, skipping", .{ name_canon, i });
            continue;
        }
        if (cfg.layouts.items.len >= max_layouts) {
            log.warn("layouts array: maximum of {d} unique layouts reached, skipping '{s}'", .{ max_layouts, raw_name });
            continue;
        }
        const layout_idx: u8 = @intCast(cfg.layouts.items.len);
        const copy = try allocator.dupe(u8, name_canon);
        cfg.layouts.append(allocator, copy) catch |err| {
            allocator.free(copy);
            return err;
        };

        if (try parseLayoutTrailing(allocator, cfg, name_canon, arr, &i)) |trail| {
            if (trail.ws_list) |ws_str| {
                try parseWorkspaceListInto(allocator, ws_str, name_canon, layout_idx, trail.variants, &cfg.workspace_layout_overrides);
            }
        }
    }
}
