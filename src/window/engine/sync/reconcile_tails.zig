//! Reconcile-ending transitions: shared fact bumps, retile modes, and layout
//! parameter actions that end in a reconcile.

const std = @import("std");
const core = @import("core");
const log = std.log.scoped(.reconcile_tails);
const model_mod = @import("model");
const pipeline = @import("pipeline");
const focus = @import("focus");
const build_options = @import("build_options");
const usable_area = @import("usable_area");
const surfaces = @import("surfaces").Surfaces;
const layout = @import("layout_provider").provider;

pub const RetileMode = enum {
    plain,
    restack,
    focus,
    focus_restack,
};

pub const RetileOpts = struct {
    mode: RetileMode = .plain,
    full_redraw: bool = false,
};

/// Fact-bump + reconcile entry. Plain/restack bump nothing here because
/// `reconcileGrab` owns the window bump; focus variants bump it here.
pub fn retile(opts: RetileOpts, ft: ?focus.FocusTransition) void {
    if (opts.full_redraw) core.layout.bump() else if (opts.mode == .focus or opts.mode == .focus_restack) core.window.bump();
    switch (opts.mode) {
        .plain => pipeline.reconcileGrab(.{}),
        .restack => pipeline.reconcileGrab(.{ .force_restack = true }),
        .focus => pipeline.reconcileGrabFocus(.{}, ft orelse .none, .before, null),
        .focus_restack => pipeline.reconcileGrabFocus(.{ .force_restack = true }, ft orelse .none, .before, null),
    }
}

pub fn currentOccupied(m: *const model_mod.Model) bool {
    return model_mod.coveringOccupantOn(m, m.current, .anchored_or_visible) != null;
}

/// Re-derive the bar's screen claim before a reconcile that reads usable area.
pub fn syncBarCovering(m: *model_mod.Model, had_cover: bool) void {
    if (had_cover == currentOccupied(m)) return;
    surfaces.updateBarVisibilityForWorkspace(m.current.index);
    core.fullscreen.bump();
}

pub fn retileWithFallback(m: *model_mod.Model, had_cover: bool, was_focused: bool) void {
    const ft: focus.FocusTransition = if (was_focused) focus.focusFallback(m, .tiling_operation) else .none;
    syncBarCovering(m, had_cover);
    retile(.{ .mode = .focus_restack }, ft);
}

const max_primary_swing: f32 = 6.0;

pub fn cycleLayoutKind(dir: i32) void {
    const m = pipeline.mut();
    cycleActiveLayout(m, dir);
    retile(.{ .full_redraw = true }, null);
}

fn cycleActiveLayout(m: *model_mod.Model, dir: i32) void {
    if (!build_options.has_tiling) return;
    const cfg = &core.getState().config.tiling;
    const p = m.viewParams();
    const next_kind = layout.cycleKind(p.kind, dir, cfg.layouts.items);
    p.kind = next_kind;
    p.variant_idx = 0;
    if (cfg.global_layout) {
        for (&m.ws) |*s| {
            s.params.kind = next_kind;
            s.params.variant_idx = 0;
        }
        m.all_view_params.kind = next_kind;
        m.all_view_params.variant_idx = 0;
    }
}

pub fn stepVariantDir(dir: i32) void {
    if (layout.count == 0) return;
    const m = pipeline.mut();
    const p = m.viewParams();
    p.variant_idx = @intCast(model_mod.wrapIndex(p.variant_idx, dir, layout.variantCount(p.kind)));
    retile(.{ .full_redraw = true }, null);
}

pub fn adjustPrimaryWidthAction(delta: f32) void {
    const m = pipeline.mut();
    layout.adjustPrimaryWidth(m, delta);
    pipeline.reconcileGrab(.{});
}

pub fn adjustPrimaryCount(delta: i32) void {
    const m = pipeline.mut();
    const p = m.viewParams();
    p.primary_count = @intCast(std.math.clamp(@as(i32, p.primary_count) + delta, 1, model_mod.max_primary_count));
    pipeline.reconcileGrab(.{});
}

pub fn adjustSecondaryBalance(delta: f32) void {
    const m = pipeline.mut();
    const p = m.viewParams();
    p.secondary_balance = std.math.clamp(p.secondary_balance + delta, -max_primary_swing, max_primary_swing);
    pipeline.reconcileGrab(.{});
}

/// swap_master exchanges the focused window with the previously focused visible one.
pub fn swapPrimaryAction(focus_swap: bool) void {
    const m = pipeline.mut();
    const focused = m.focused orelse return;
    const mru = m.ws[m.current.index].focus_mru.constSlice();
    if (mru.len < 2 or mru[0] != focused) return;
    const displaced = focus.previousFocusCandidate(m, m.current, focused) orelse return;
    layout.swapFocusedWithPrevious(m);
    var ft: focus.FocusTransition = .none;
    if (focus_swap) ft = focus.prepareAndSetFocus(m, displaced, .tiling_operation);
    retile(.{ .mode = .focus }, ft);
}

pub fn moveFocused(delta: i32) void {
    const m = pipeline.mut();
    const win = m.focused orelse return;
    layout.stepTiled(m, win, delta);
    pipeline.reconcileGrab(.{});
}

const ViewportContext = struct {
    active: bool,
    tiled_count: usize,
    slot_w: i32,
    max_off: i32,
};

const viewport_inactive: ViewportContext = .{ .active = false, .tiled_count = 0, .slot_w = 0, .max_off = 0 };

fn viewportContext(m: *const model_mod.Model) ViewportContext {
    const p = m.viewParamsConst();
    const n = model_mod.tiledCountOnWs(m, m.current);
    const wa = usable_area.workArea(core.getState().screen);
    const vp = layout.viewport(p.kind, n, wa.width) orelse return viewport_inactive;
    return .{ .active = true, .tiled_count = n, .slot_w = vp.slot_w, .max_off = vp.max_off };
}

fn commitViewport(p: *model_mod.LayoutParams, sc: ViewportContext, offset: i64, count: usize) void {
    p.viewport_offset = @intCast(std.math.clamp(offset, 0, @max(0, sc.max_off)));
    p.viewport_prev_count = @intCast(count);
}

pub fn viewportStep(dir: i32) void {
    const vp = activeViewport() orelse return;
    const p = vp.p;
    const sc = vp.sc;
    commitViewport(p, sc, @as(i64, p.viewport_offset) + @as(i64, dir) * @as(i64, sc.slot_w), sc.tiled_count);
    pipeline.reconcileGrab(.{});
}

fn snapViewportParamsToFocused() void {
    const vp = activeViewport() orelse return;
    const m = vp.m;
    const p = vp.p;
    const sc = vp.sc;
    const win = m.focused orelse return;
    var order_buf: [model_mod.store_capacity]model_mod.WindowId = undefined;
    const n = model_mod.tiledOrderOnWs(m, m.current, &order_buf);
    const i = std.mem.indexOfScalar(model_mod.WindowId, order_buf[0..n], win) orelse return;
    const wa = usable_area.workArea(core.getState().screen);
    const slot_w: i64 = sc.slot_w;
    const slot_left = @as(i64, @intCast(i)) * slot_w - p.viewport_offset;
    const snapped = if (slot_left < 0)
        @as(i64, @intCast(i)) * slot_w
    else if (slot_left + slot_w > wa.width)
        @as(i64, @intCast(i)) * slot_w + slot_w - @as(i64, wa.width)
    else
        p.viewport_offset;
    commitViewport(p, sc, snapped, n);
}

pub fn snapViewportFocusedDuty() void {
    snapViewportParamsToFocused();
}

fn activeViewport() ?struct { m: *model_mod.Model, p: *model_mod.LayoutParams, sc: ViewportContext } {
    if (layout.count == 0) return null;
    const m = pipeline.mut();
    const p = m.viewParams();
    const sc = viewportContext(m);
    if (!sc.active) return null;
    return .{ .m = m, .p = p, .sc = sc };
}
