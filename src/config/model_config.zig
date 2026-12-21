//! Config-to-model seeding: resolve layout params and stamp workspaces.

const std = @import("std");
const core = @import("core");
const model_mod = @import("model");
const pipeline = @import("pipeline");
const port = @import("layout_port");
const layout = @import("layout_provider").provider;
const log = std.log.scoped(.model_config);
const build_options = @import("build_options");

pub fn templateFrom(cfg: anytype) model_mod.LayoutParams {
    const default_kind: u8 = port.kindFallingBack(&layout, cfg.defaultLayout(), port.default_kind);
    return .{
        .kind = default_kind,
        .variant_idx = resolveVariant(cfg, default_kind, null),
        .primary_count = model_mod.capPrimaryCount(cfg.master_count),
        .primary_width = 0.5,
        .secondary_balance = 0,
    };
}

pub fn applyOverrides(
    m: *model_mod.Model,
    cfg: anytype,
    default_kind: u8,
) void {
    const layout_overrides = cfg.workspaceLayoutLookup();
    const count_overrides = cfg.masterCountLookup();

    for (&m.ws, 0..) |*s, i| {
        const id: u8 = @intCast(i);
        if (layout_overrides[id]) |oi| {
            const o = cfg.workspace_layout_overrides.items[oi];
            const kind = if (o.layout_idx < cfg.layouts.items.len)
                port.kindFallingBack(
                    &layout,
                    cfg.layouts.items[o.layout_idx],
                    default_kind,
                )
            else
                default_kind;
            s.params.kind = kind;
            s.params.variant_idx = resolveVariant(cfg, kind, o.variant);
        }
        if (count_overrides[id]) |mc| s.params.primary_count = model_mod.capPrimaryCount(mc);
    }
}

pub fn seedParamsFromConfig() void {
    if (comptime !build_options.has_tiling) return;
    const cfg = &core.getState().config.tiling;
    const tpl = templateFrom(cfg);

    const m = pipeline.mut();
    applyConfigReload(m, tpl);
    applyOverrides(m, cfg, tpl.kind);
}

pub fn applyConfigReload(m: *model_mod.Model, tpl: model_mod.LayoutParams) void {
    for (&m.ws) |*s| {
        // Preserve runtime viewport state across config reload.
        const keep_offset = s.params.viewport_offset;
        const keep_prev_count = s.params.viewport_prev_count;
        s.params = tpl;
        s.params.viewport_offset = keep_offset;
        s.params.viewport_prev_count = keep_prev_count;
    }
    const keep_offset = m.all_view_params.viewport_offset;
    const keep_prev_count = m.all_view_params.viewport_prev_count;
    m.all_view_params = tpl;
    m.all_view_params.viewport_offset = keep_offset;
    m.all_view_params.viewport_prev_count = keep_prev_count;
    m.all_view_params_seeded = m.all_view_active;
}

fn resolveVariant(
    cfg: anytype,
    kind: u8,
    override_variant: ?[]const u8,
) u8 {
    var value_string: ?[]const u8 = override_variant;
    const status = layout.status(kind);
    var v_idx: u8 = 0;
    if (status.active) {
        if (value_string == null) value_string = cfg.variants.get(status.name);
        if (value_string) |vs| {
            if (layout.hasVariantParse(kind)) {
                v_idx = layout.variantParse(kind, vs) orelse blk: {
                    if (override_variant != null)
                        log.warn("Config: workspace layout variant '{s}' ignored — not a variant of the active layout", .{vs})
                    else
                        log.warn("Unknown {s} variants '{s}', using default", .{ status.name, vs });
                    break :blk 0;
                };
            } else if (override_variant != null) {
                log.warn("Config: workspace layout variant ignored — not a variant of the active layout", .{});
            }
        }
    }
    return v_idx;
}

pub fn reloadAndReconcile() void {
    seedParamsFromConfig();
    pipeline.reconcileGrab(.{});
}
