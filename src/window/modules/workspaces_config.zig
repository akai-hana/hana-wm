//! Workspaces config fragment: [workspaces] knobs and workspace-rule parsers.

const std = @import("std");
const log = std.log.scoped(.workspaces_config);
const model = @import("model");
const parser = @import("parser");
const types = @import("types");
const knob = @import("knob");

pub const Config = struct {
    count: u8 = types.default_workspace_count,
    pinning: bool = true,
    rules: std.ArrayList(types.Rule) = .empty,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        for (self.rules.items) |rule| allocator.free(rule.class_name);
        self.rules.deinit(allocator);
    }
};

pub const knobs = [_]knob.Knob{
    knob.knob(&.{ knob.place(types.section_bar_modules_workspaces, "count"), knob.place(types.section_workspaces, "count") }, "count", .{ .int = .{ .T = u8, .min = 1, .max = model.max_workspaces } }),
    knob.knob(&.{knob.place(types.section_workspaces, "pinning")}, "pinning", .b),
};

comptime {
    knob.validateTable(Config, &knobs, &.{});
}

pub const sections = &[_][]const u8{
    types.section_workspaces,
    types.section_workspace_rules,
    types.section_rules,
};

pub const section_prefixes = &[_][]const u8{
    types.section_prefix_workspace_rules,
    types.section_prefix_rules,
};

pub const inert_families = &[_]types.InertFamily{
    .{ .parent = types.section_rules, .child_prefix = types.section_prefix_rules },
    .{ .parent = types.section_workspace_rules, .child_prefix = types.section_prefix_workspace_rules },
};

pub const accumulate_exempt = &[_]types.SectionKey{
    .{ .section = types.section_workspace_rules },
    .{ .section = types.section_rules },
};

pub const fallback_sections = &[_][]const u8{ "workspaces", "workspace", "rules" };

pub fn parse(allocator: std.mem.Allocator, doc: *parser.Document) !Config {
    var cfg: Config = .{};
    errdefer cfg.deinit(allocator);
    try knob.applyAll(Config, doc, allocator, &cfg, &knobs);
    try parseRules(allocator, doc, &cfg);
    return cfg;
}

pub fn validate(_: *const Config) !void {}

fn checkWorkspaceBound(ws_1based: usize, context: []const u8, max: usize) bool {
    if (!types.workspaceInRange(ws_1based, max)) {
        log.warn("{s}: workspace {} out of 1..{} range, skipping", .{ context, ws_1based, max });
        return false;
    }
    return true;
}

fn addRule(allocator: std.mem.Allocator, cfg: *Config, class_name: []const u8, ws_1based: ?usize) !void {
    const copy = try allocator.dupe(u8, class_name);
    errdefer allocator.free(copy);
    try cfg.rules.append(allocator, .{
        .class_name = copy,
        .workspace = if (ws_1based) |w| @intCast(w - 1) else 0,
        .float = (ws_1based == null),
    });
}

pub fn parseRules(allocator: std.mem.Allocator, doc: *parser.Document, cfg: *Config) !void {
    if (doc.getSection(types.section_workspace_rules)) |s| try parseWorkspaceRuleSection(allocator, cfg, s);
    if (doc.getSection(types.section_rules)) |s| {
        var iter = s.orderedIterator();
        while (iter.next()) |entry| try tryAddClassRule(allocator, cfg, entry.key, entry.value);
    }
    try parseNumberedRuleSections(allocator, doc, cfg);
}

fn parseNumberedRuleSections(allocator: std.mem.Allocator, doc: *parser.Document, cfg: *Config) !void {
    var section_iter = doc.sections.iterator();
    while (section_iter.next()) |entry| {
        const name = entry.key_ptr.*;
        const suffix_len = if (std.mem.startsWith(u8, name, types.section_prefix_workspace_rules)) types.section_prefix_workspace_rules.len else if (std.mem.startsWith(u8, name, types.section_prefix_rules)) types.section_prefix_rules.len else continue;
        const ws_num = std.fmt.parseInt(usize, name[suffix_len..], 10) catch {
            log.warn("Section [{s}]: workspace suffix is not a number, skipping", .{name});
            continue;
        };
        if (!checkWorkspaceBound(ws_num, name, cfg.count)) continue;
        var iter = entry.value_ptr.orderedIterator();
        while (iter.next()) |class_entry| try addRule(allocator, cfg, class_entry.key, ws_num);
    }
}

fn tryAddClassRule(allocator: std.mem.Allocator, cfg: *Config, class_name: []const u8, value: parser.Value) !void {
    if (value.asScalar([]const u8)) |s| {
        if (std.mem.eql(u8, s, "float")) {
            try addRule(allocator, cfg, class_name, null);
            return;
        }
        log.warn("Rule for '{s}' has string value '{s}', only integer or \"float\" supported, skipping", .{ class_name, s });
        return;
    }
    const ws_num = value.asScalar(i64) orelse {
        log.warn("Rule for '{s}' has non-integer value, skipping", .{class_name});
        return;
    };
    if (ws_num < 1)
        log.warn("Rule workspace {d} for '{s}' below minimum 1, skipping", .{ ws_num, class_name })
    else if (checkWorkspaceBound(@intCast(ws_num), class_name, cfg.count))
        try addRule(allocator, cfg, class_name, @intCast(ws_num));
}

fn countLeadingDigits(s: []const u8) usize {
    var n: usize = 0;
    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
    return n;
}

fn parseWorkspaceRuleSection(allocator: std.mem.Allocator, cfg: *Config, rules_section: *parser.Section) !void {
    var iter = rules_section.orderedIterator();
    while (iter.next()) |entry| {
        const digit_run = countLeadingDigits(entry.key);
        if (digit_run == 0) {
            try tryAddClassRule(allocator, cfg, entry.key, entry.value);
            continue;
        }
        if (digit_run != entry.key.len) {
            log.warn("[workspace.rules]: key '{s}' starts with a digit but isn't a workspace number, treating it as a class name", .{entry.key});
            try tryAddClassRule(allocator, cfg, entry.key, entry.value);
            continue;
        }
        const ws_num = std.fmt.parseInt(usize, entry.key, 10) catch {
            log.warn("[workspace.rules]: workspace number '{s}' is too large, skipping", .{entry.key});
            continue;
        };
        if (!checkWorkspaceBound(ws_num, entry.key, cfg.count)) continue;
        if (entry.value.asArray()) |arr|
            for (arr) |item| if (item.asScalar([]const u8)) |class_name| try addRule(allocator, cfg, class_name, ws_num);
    }
}
