//! Layout-name canonicalization and grammar.

const std = @import("std");
const types = @import("types");

pub fn canonicalLayoutName(name: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(name, "master-stack") or
        std.ascii.eqlIgnoreCase(name, "master_stack"))
        return types.canon_master_layout;
    return name;
}

pub const layout_name_grammar = std.StaticStringMap(void).initComptime(.{
    .{ "master", {} },  .{ "master-stack", {} }, .{ "master_stack", {} },
    .{ "monocle", {} }, .{ "grid", {} },         .{ "fibonacci", {} },
    .{ "leaf", {} },    .{ "scroll", {} },
});

pub const max_layout_name = types.max_config_name;

pub fn normalizeLayoutName(buf: *[max_layout_name]u8, name: []const u8) ?[]const u8 {
    return types.lowerSlice(max_layout_name, buf, name);
}

pub fn isLayoutName(name: []const u8) bool {
    var buf: [max_layout_name]u8 = undefined;
    const lowered = normalizeLayoutName(&buf, name) orelse return false;
    return layout_name_grammar.has(lowered);
}
