//! Tiling contract: generated layout registry and layout hook set.

const model = @import("model");
const port = @import("layout_port");

pub const tiling_mods: []const Layout = &@import("tiling_modules").modules;
pub const default_kind: u8 = port.default_kind;

pub fn moduleOfRegistry(mods: []const Layout, kind: u8) ?*const Layout {
    if (kind >= mods.len) return null;
    return &mods[kind];
}

pub fn moduleOf(kind: u8) ?*const Layout {
    return moduleOfRegistry(tiling_mods, kind);
}

pub const Layout = struct {
    name: []const u8 = "",
    compute: ?*const fn (*const View, *List) void = null,
    variant_count: u8 = 1,
    fifo_variant: ?u8 = null,
    variant_parse: ?*const fn ([]const u8) ?u8 = null,
    slotWidth: ?*const fn (u16) i32 = null,
    maxOffset: ?*const fn (usize, i32, u16) i32 = null,
    preReconcile: ?*const fn (model.LayoutParams, usize, u16) model.LayoutParams = null,
    splitPlan: ?*const fn (
        *const model.Model,
        model.WindowId,
        port.SplitEdge,
        model.Rect,
        model.Rect,
        bool,
    ) ?port.SplitPlan = null,
    icon: ?[]const u8 = null,
    indicators: ?[]const []const u8 = null,
};

pub const View = port.Request;
pub const List = port.List;
pub const Placement = port.Placement;
pub const parked_rect: model.Rect = port.parked_rect;
pub const HintsView = port.HintsView;
pub const Env = port.Env;
