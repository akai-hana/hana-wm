//! Shared config vocabulary: value types, section names, and ownership helpers.

const std = @import("std");
const action = @import("action");

pub const max_workspace_number_1based: usize = 255;
pub const default_min_window_dim: u16 = 50;
pub const default_workspace_count: u8 = 9;

pub const ScalableValue = struct {
    value: f32,
    is_percentage: bool,

    pub inline fn absolute(val: f32) ScalableValue {
        return .{ .value = val, .is_percentage = false };
    }
    pub inline fn percentage(val: f32) ScalableValue {
        return .{ .value = val, .is_percentage = true };
    }
};

pub const Color = struct {
    argb: u32,
    // Explicit alpha owns transparency; legacy six-digit colors obey the bar-wide fade.
    explicit_alpha: bool = false,

    pub inline fn legacy(value: u32) Color {
        return .{ .argb = value };
    }
    pub inline fn rgba(value: u32) Color {
        return .{ .argb = value, .explicit_alpha = true };
    }
    pub inline fn raw(self: Color) u32 {
        return self.argb;
    }
    pub inline fn eql(self: Color, other: Color) bool {
        return self.argb == other.argb and self.explicit_alpha == other.explicit_alpha;
    }
};

pub inline fn argb(value: u32) Color {
    return .{ .argb = value };
}

pub const opaque_alpha: u32 = 0xFF_00_00_00;
pub const max_color: u32 = 0xFF_FF_FF;

pub inline fn alphaOf(color: Color) u8 {
    return @truncate(color.argb >> 24);
}

pub fn workspaceInRange(ws_1based: usize, max: usize) bool {
    return ws_1based >= 1 and
        ws_1based <= max_workspace_number_1based and
        ws_1based <= max;
}

pub const section_tiling = "tiling";
pub const section_bar = "bar";
pub const section_bar_properties = "bar.properties";
pub const section_rules = "rules";
pub const section_workspace_rules = "workspace.rules";
pub const section_core = "core";
pub const section_tiling_layouts_master_stack = "tiling.layouts.master-stack";
pub const section_binds = "binds";
pub const section_binds_alt = "Keybindings";
pub const section_drag = "drag";
pub const section_display = "display";
pub const section_fullscreen = "fullscreen";
pub const section_workspaces = "workspaces";
pub const section_bar_modules_workspaces = "bar.modules.workspaces";

pub const section_prefix_tiling = "tiling.";
pub const section_prefix_tiling_layouts = "tiling.layouts.";
pub const section_prefix_workspace_rules = "workspace.rules.";
pub const section_prefix_rules = "rules.";
pub const section_prefix_bar_layout = "bar.layout.";

pub const SectionKey = struct {
    section: []const u8,
    key: []const u8 = "",
};

pub const InertFamily = struct {
    parent: []const u8,
    child_prefix: []const u8 = "",
    child_exact: []const u8 = "",
};

pub const embedded_fallback_label = "<embedded fallback>";
pub const palette_primary_color = "primary_color";
pub const palette_secondary_color = "secondary_color";
pub const palette_alternative_color = "alternative_color";
pub const palette_text_color = "text_color";

pub const Dir = action.Dir;
pub const Action = action.Action;

pub const Keybind = struct {
    modifiers: u16,
    keysym: u32,
    action: Action,
};

pub const MouseBind = struct {
    modifiers: u16,
    button: u8,
    action: Action,
};

pub const max_config_name = 32;

pub inline fn lowerSlice(comptime max_len: usize, buf: *[max_len]u8, str: []const u8) ?[]const u8 {
    if (str.len > max_len) return null;
    _ = std.ascii.lowerString(buf[0..str.len], str);
    return buf[0..str.len];
}

pub fn enumFromString(comptime T: type, str: []const u8) ?T {
    const map = T.string_map;
    var buf: [max_config_name]u8 = undefined;
    return map.get(lowerSlice(max_config_name, &buf, str) orelse return null);
}

pub const canon_master_layout = "master";

pub const keep_capacity = true;
pub const free_storage = false;

pub inline fn freeStrings(
    list: *std.ArrayList([]const u8),
    allocator: std.mem.Allocator,
    retain_capacity: bool,
) void {
    for (list.items) |s| allocator.free(s);
    if (retain_capacity) list.clearRetainingCapacity() else list.deinit(allocator);
}

pub fn freeStringMap(
    map: *std.StringHashMapUnmanaged([]const u8),
    allocator: std.mem.Allocator,
    retain_capacity: bool,
) void {
    var it = map.iterator();
    while (it.next()) |e| {
        allocator.free(e.key_ptr.*);
        allocator.free(e.value_ptr.*);
    }
    if (retain_capacity) map.clearRetainingCapacity() else map.deinit(allocator);
}

pub const CoreConfig = struct {
    keybindings: std.ArrayList(Keybind) = .empty,
    mouse_bindings: std.ArrayList(MouseBind) = .empty,
    dpi: ?f32 = null,
    key_repeat: bool = false,

    pub fn deinit(self: *CoreConfig, allocator: std.mem.Allocator) void {
        for (self.keybindings.items) |*kb| kb.action.deinit(allocator);
        self.keybindings.deinit(allocator);

        for (self.mouse_bindings.items) |*mb| mb.action.deinit(allocator);
        self.mouse_bindings.deinit(allocator);
    }
};

pub const Rule = struct {
    class_name: []const u8,
    workspace: u8,
    float: bool = false,
};

pub const default_focused_border: Color = .{ .argb = opaque_alpha | 0x5294E2 };
pub const default_unfocused_border: Color = .{ .argb = opaque_alpha | 0x383C4A };
pub const default_accent: Color = .{ .argb = opaque_alpha | 0x61AFEF };
pub const default_bar_bg: Color = .{ .argb = opaque_alpha | 0x222222 };
pub const default_bar_fg: Color = .{ .argb = opaque_alpha | 0xBBBBBB };
pub const default_bar_selected_bg: Color = .{ .argb = opaque_alpha | 0x005577 };
pub const default_bar_selected_fg: Color = .{ .argb = opaque_alpha | 0xEEEEEE };

pub const default_clock_format: []const u8 = "%Y-%m-%d %H:%M:%S";
pub const default_run_prompt: []const u8 = "run: ";
pub const default_indicator_focused: []const u8 = "■";
pub const default_indicator_unfocused: []const u8 = "□";
