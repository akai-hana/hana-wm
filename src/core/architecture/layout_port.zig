//! The generic layout port owned by the mandatory core layer.

const std = @import("std");
const model = @import("model");
const bounded = @import("bounded");

const log = std.log.scoped(.layout);

pub const default_kind: u8 = 0;

pub const parked_rect: model.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

pub const Placement = struct { win: model.WindowId, rect: model.Rect, visible: bool };

pub const List = bounded.BoundedList(Placement, model.store_capacity);

pub const HintsView = []const model.SizeHints;

pub const Env = struct { margins: model.Margins = .{}, min_dim: u16 = 0, primary_on_right: bool = false };

pub const Request = struct {
    order: []const model.WindowId,
    params: *const model.LayoutParams,
    workarea: model.Rect,
    hints: HintsView,
    focused: ?model.WindowId,
    env: Env = .{},

    pub fn hintsFor(self: Request, win: model.WindowId) model.SizeHints {
        std.debug.assert(self.order.len == self.hints.len);
        for (self.order, self.hints) |w, h| {
            if (w == win) return h;
        }
        return .{};
    }
};

pub const Status = struct { active: bool = false, name: []const u8 = "", icon: ?[]const u8 = null, variant_count: u8 = 1, variant_indicators: ?[]const []const u8 = null };

pub const SplitEdge = enum { left, right, top, bottom };

pub const SplitKnob = enum { primary, balance };

pub const SplitPlan = struct { knob: SplitKnob = .primary, sign: f32 = 1, start: f32 = 0, wa_w: f32 = 1, wa_h: f32 = 1 };

pub const Viewport = struct { slot_w: i32, max_off: i32 };

// Capability groups keep the adapter readable as layouts grow; each group has
// inert defaults so `null_provider` works when tiling is absent.
pub const Query = struct {
    count: usize = 0,
    compute: *const fn (kind: u8, req: *const Request, out: *List) void = noCompute,
    status: *const fn (kind: u8) Status = noStatus,
    indexByName: *const fn (name: []const u8) ?u8 = noIndex,
    nameFor: *const fn (kind: u8) []const u8 = noName,
    variantCount: *const fn (kind: u8) u8 = oneVariant,
    hasVariantParse: *const fn (kind: u8) bool = noVariantParse,
    variantParse: *const fn (kind: u8, value: []const u8) ?u8 = noVariant,
    cycleKind: *const fn (kind: u8, dir: i32, names: []const []const u8) u8 = sameKind,
};

pub const Geometry = struct {
    preReconcile: *const fn (kind: u8, params: model.LayoutParams, count: usize, wa_width: u16) ?model.LayoutParams = noPreReconcile,
    viewport: *const fn (kind: u8, count: usize, wa_width: u16) ?Viewport = noViewport,
    spawnHeadSlot: *const fn (*const model.Model, model.WSId) ?usize = noSpawnHead,
    splitPlan: *const fn (*const model.Model, model.WindowId, SplitEdge, model.Rect, model.Rect, bool, u8) ?SplitPlan = noSplitPlan,
};

pub const Mutation = struct {
    reorderTiled: *const fn (*model.Model, model.WindowId, usize) void = noReorder,
    stepTiled: *const fn (*model.Model, model.WindowId, i32) void = noStep,
    swapFocusedWithPrevious: *const fn (*model.Model) void = noSwap,
    adjustPrimaryWidth: *const fn (*model.Model, f32) void = noAdjust,
};

pub const Provider = struct {
    query: Query = .{},
    geometry: Geometry = .{},
    mutation: Mutation = .{},
};

pub const null_provider: Provider = .{};

pub fn kindFallingBack(provider: *const Provider, name: []const u8, fallback: u8) u8 {
    if (provider.query.indexByName(name)) |k| return k;
    log.warn("Config: layout name '{s}' did not resolve to a registered layout; " ++
        "using layout '{s}'", .{ name, provider.query.nameFor(fallback) });
    return fallback;
}

fn noCompute(_: u8, _: *const Request, _: *List) void {}

fn noStatus(_: u8) Status {
    return .{};
}

fn noIndex(_: []const u8) ?u8 {
    return null;
}

fn noName(_: u8) []const u8 {
    return "";
}

fn oneVariant(_: u8) u8 {
    return 1;
}

fn noVariantParse(_: u8) bool {
    return false;
}

fn noVariant(_: u8, _: []const u8) ?u8 {
    return null;
}

fn sameKind(kind: u8, _: i32, _: []const []const u8) u8 {
    return kind;
}

fn noPreReconcile(_: u8, _: model.LayoutParams, _: usize, _: u16) ?model.LayoutParams {
    return null;
}

fn noViewport(_: u8, _: usize, _: u16) ?Viewport {
    return null;
}

fn noSpawnHead(_: *const model.Model, _: model.WSId) ?usize {
    return null;
}

fn noSplitPlan(_: *const model.Model, _: model.WindowId, _: SplitEdge, _: model.Rect, _: model.Rect, _: bool, _: u8) ?SplitPlan {
    return null;
}

fn noReorder(_: *model.Model, _: model.WindowId, _: usize) void {}

fn noStep(_: *model.Model, _: model.WindowId, _: i32) void {}

fn noSwap(_: *model.Model) void {}

fn noAdjust(_: *model.Model, _: f32) void {}
