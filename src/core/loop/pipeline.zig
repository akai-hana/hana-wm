//! Model-pipeline glue: owns the global Model, builds reconcile.Ctx per tick, runs sync/reconcile/grab phases, and exposes layout queries.
//!
//! Lifecycle/ownership:
//! - `runtime` is process-lifetime state. `init()` runs after `core.init()` and
//!   resets the model while reusing the X connection cached in `sink_obj`.
//!   Tests re-arm the model by calling `init()` again through the fixture.
//! - `state()`/`mut()` require a ready model; calling either before `init()`
//!   panics with the missing-lifecycle diagnostic below.
//! - `ctx()` is scratch owned by the active server grab (or rebuilt for the
//!   next non-grab caller). `currentCtx()` is valid only while `grab_depth > 0`.

const std = @import("std");
const model_mod = @import("model");
const core = @import("core");
const focus = @import("focus");
const types = @import("types");
const window_state_ops = @import("window_state_ops");
const xcb_sink = @import("sink");
const usable_area = @import("usable_area");
const build_options = @import("build_options");
const log = std.log.scoped(.pipeline);
const profile = @import("profile");
const port = @import("layout_port");
const layout = @import("layout_provider").provider;
const scaling = @import("scaling");
const reconcile = @import("reconcile");
const sink = @import("sink");
// Border colors are supplied by startup (window.borderColorOf) instead of
// importing window here. The remaining pipeline -> layout_provider -> tiling
// -> layout modules -> pipeline cycle is accepted: the pipeline owns the model
// and the layout adapters query/update it through this module.

pub const BorderColorOf = *const fn (model_mod.WindowId, *const model_mod.Model) u32;

const Runtime = struct {
    model: model_mod.Model = .{},
    sink_obj: xcb_sink.XcbSink = undefined,
    ctx: reconcile.Ctx = undefined,
    grab_depth: u32 = 0,
    border_color_of: BorderColorOf = undefined,
};
var runtime: Runtime = .{};

pub fn init(border_color_of: BorderColorOf) void {
    if (!core.isReady()) @panic("pipeline.init() called before core.init()");
    runtime.model = .{}; // bounded lists: no allocator inside the model
    runtime.sink_obj = .{ .conn = core.getState().conn };
    runtime.grab_depth = 0;
    runtime.border_color_of = border_color_of;
    core.markModelReady();
    reconcile.init();
}

pub fn clearFocusMru() void {
    if (!core.isModelReady()) return;
    for (&runtime.model.ws) |*s| s.focus_mru.clear();
}

pub inline fn state() *const model_mod.Model {
    if (!core.isModelReady()) @panic("pipeline.state() called before pipeline.init()");
    return &runtime.model;
}

pub inline fn mut() *model_mod.Model {
    if (!core.isModelReady()) @panic("pipeline.mut() called before pipeline.init()");
    return &runtime.model;
}

pub inline fn getCurrentLayout() u8 {
    if (core.isModelReady()) return state().viewParamsConst().kind;
    if (comptime !build_options.has_tiling) return port.default_kind;
    return defaultIndexForLayoutName(core.getState().config.tiling.defaultLayout());
}

pub inline fn getCurrentVariantIdx() usize {
    return @intCast(state().viewParamsConst().variant_idx);
}

pub fn defaultIndexForLayoutName(name: []const u8) u8 {
    if (comptime !build_options.has_tiling) return port.default_kind;
    return port.kindFallingBack(&layout, name, port.default_kind);
}

pub inline fn syncSink() sink.Sink {
    return (&runtime.sink_obj).sink();
}

fn ctx() *reconcile.Ctx {
    // Inside a server grab the ctx belongs to the operation that took the grab:
    // rebuilding it would recompute workarea/bar_win under a committed body and
    // re-run pre-reconcile duties after geometry was applied.
    assertGrab(runtime.grab_depth == 0);
    const cs = core.getState();
    const m = state();
    const screen_h = cs.screen.height_in_pixels;
    const env: port.Env = if (comptime !build_options.has_tiling)
        .{ .margins = .{ .gap = 0, .border = 0 }, .min_dim = types.default_min_window_dim, .primary_on_right = false }
    else
        .{
            .margins = .{
                .gap = scaling.scaleBorderWidth(cs.config.tiling.gap_width, screen_h),
                .border = core.borderWidth(),
            },
            .min_dim = cs.config.tiling.min_window_dim,
            .primary_on_right = cs.config.tiling.master_side == .right,
        };
    runtime.ctx = .{
        .sink = syncSink(),
        .screen = .{ .x = 0, .y = 0, .width = cs.screen.width_in_pixels, .height = screen_h },
        .workarea = usable_area.workArea(cs.screen),
        .env = env,
        .color_of = runtime.border_color_of,
        .bar_win = usable_area.mappedSurfaceWindow(),
        // Resolved once here through the same provider the bar reads.
        .layout_active = layout.query.status(m.viewParamsConst().kind).active,
    };
    return &runtime.ctx;
}

fn preReconcileDuties() void {
    if (layout.query.count == 0) return;
    // Internal choke point: writes through window_state_ops.applyViewParamsDelta.
    const ws = runtime.model.current;
    const p = runtime.model.viewParamsConst().*;
    const n = model_mod.tiledCountOnWs(&runtime.model, ws);
    const wa = usable_area.workArea(core.getState().screen);
    const next = layout.geometry.preReconcile(p.kind, p, n, wa.width) orelse return;
    window_state_ops.applyViewParamsDelta(&runtime.model, next);
}

pub fn currentCtx() *reconcile.Ctx {
    assertGrab(runtime.grab_depth > 0);
    return &runtime.ctx;
}

inline fn assertGrab(cond: bool) void {
    if (comptime build_options.strict_grabs) {
        if (!cond) std.debug.panic("pipeline: server-grab depth invariant violated (expected zero for ctx(), nonzero for currentCtx())", .{});
    }
}

pub const ScopedGrab = struct {
    c: ?*reconcile.Ctx,
    s: sink.Sink,

    pub fn deinit(self: ScopedGrab) void {
        if (runtime.grab_depth == 0) @panic("ScopedGrab.deinit: grab already released (deinit called twice?)");
        runtime.grab_depth -= 1;
        self.s.ungrabAndFlush();
    }

    pub fn reconcileNow(self: ScopedGrab, o: reconcile.Opts) void {
        const c = self.c orelse @panic("ScopedGrab.reconcileNow: grabOnly token has no reconcile ctx (use grabScoped)");
        // Refresh screen-derived fields from live state immediately before geometry
        // is emitted: a surface can change what it claims while the grab is held.
        c.workarea = usable_area.workArea(core.getState().screen);
        c.bar_win = usable_area.mappedSurfaceWindow();
        reconcile.run(&runtime.model, c, o);
        model_mod.debugCheckInvariants(&runtime.model);
    }
};

pub fn grabScoped() ScopedGrab {
    assertGrab(runtime.grab_depth == 0);
    preReconcileDuties();
    const c = ctx();
    const s = syncSink();
    s.grabServer();
    runtime.grab_depth += 1;
    return .{ .c = c, .s = s };
}

pub fn grabOnly() ScopedGrab {
    assertGrab(runtime.grab_depth == 0);
    const s = syncSink();
    s.grabServer();
    runtime.grab_depth += 1;
    return .{ .c = null, .s = s };
}

const retile_prof = profile.WindowedProfiler(build_options.profile_key, "[RETILE_PROF] last {} grab-retiles: avg={d:.0}ns min={d}ns max={d}ns", std.log.info);

pub inline fn reconcileGrab(o: reconcile.Opts) void {
    core.window.bump();
    const t0: i128 = if (retile_prof.enabled) core.monotonicNs() else 0;
    defer if (retile_prof.enabled) retile_prof.note(core.monotonicNs() - t0);
    const g = grabScoped();
    defer g.deinit();
    g.reconcileNow(o);
}

pub const FocusOrder = enum { before, after };

pub inline fn reconcileGrabFocus(o: reconcile.Opts, t: focus.FocusTransition, order: FocusOrder, duty: ?*const fn () void) void {
    if (order == .after and duty != null)
        @panic("reconcileGrabFocus: duty requires FocusOrder.before");
    const g = grabScoped();
    defer g.deinit();
    if (order == .before) {
        focus.applyPendingFocus(t);
        if (duty) |d| d();
    }
    g.reconcileNow(o);
    if (order == .after) focus.applyPendingFocus(t);
}
