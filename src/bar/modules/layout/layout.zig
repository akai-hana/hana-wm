//! Layout icon bar segment.

const bar_config = @import("bar.config");
const drawing = @import("drawing");
const window = @import("window");
const pipeline = @import("pipeline");
const layout = @import("layout_provider").provider;
const bar_contract = @import("bar.contract");
const segmod = @import("segment");

// The active layout's bar metadata comes from the generic provider status, so
// this segment names no tiling type and needs no registry local.

const fallback_icon = "><>";

fn getIcon() []const u8 {
    const status = layout.query.status(pipeline.getCurrentLayout());
    return status.icon orelse fallback_icon;
}

fn draw(dc: *drawing.DrawContext, config: *const bar_config.Config, height: u16, start_x: u16) !bar_contract.Painted {
    return segmod.drawAndStore("layout", dc, config, height, start_x, getIcon());
}

pub const module = segmod.module("layout", draw, window.cycleLayoutKind, .{ .mode = .measured_relayout });
