//! Layout variants bar module.

const bar_config = @import("bar.config");
const drawing = @import("drawing");
const pipeline = @import("pipeline");
const window = @import("window");
const layout = @import("layout_provider").provider;
const bar_contract = @import("bar.contract");
const segmod = @import("segment");

// The active layout's variant metadata comes from the generic provider status,
// so this segment names no tiling type and needs no registry local.

const no_variant_icon = "";

fn getIndicator() []const u8 {
    const status = layout.query.status(pipeline.getCurrentLayout());
    const inds = status.variant_indicators orelse return no_variant_icon;
    const idx = pipeline.getCurrentVariantIdx();
    if (idx >= inds.len) return no_variant_icon;
    return inds[idx];
}

fn draw(dc: *drawing.DrawContext, config: *const bar_config.Config, height: u16, start_x: u16) !bar_contract.Painted {
    return segmod.drawAndStore("variants", dc, config, height, start_x, getIndicator());
}

pub const module = segmod.module("variants", draw, window.stepVariantDir, .{ .mode = .measured_relayout });
