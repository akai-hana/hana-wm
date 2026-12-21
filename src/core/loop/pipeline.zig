//! Model-pipeline glue: owns the global Model, builds reconcile.Ctx per tick,
//! exposes slot entry points and reconcile hooks. The X-free half lives in
//! core/model.zig and tiling/.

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
// Cycle-accepted: pipeline -> window -> registry -> window_modules -> any module ->
// pipeline. Needed only for the borders color hook.
const window = @import("window");

var instance: model_mod.Model = undefined;

pub fn init() void {
    instance = .{}; // bounded lists: no allocator inside the model
    g_sink = .{ .conn = core.getState().conn };
    core.markModelReady();
    reconcile.init();
}

/// Clear every workspace's focus MRU. Boot zeroing already clears it; this is
/// for the window layer's deinit/init reset discipline, which cycles without a
/// pipeline re-init. Gated so pre-model callers no-op.
pub fn clearFocusMru() void {
    if (!core.isModelReady()) return;
    for (&instance.ws) |*s| s.focus_mru.clear();
}

/// READ-ONLY access to the WM model: the compiler is the mutation tripwire.
pub inline fn state() *const model_mod.Model {
    if (!core.isModelReady()) @panic("pipeline.state() called before init()");
    return &instance;
}

/// MUTABLE access to the WM model. Deliberately bumps NO fact revision; the
/// bump policy lives with the model-owner role.
pub inline fn mut() *model_mod.Model {
    if (!core.isModelReady()) @panic("pipeline.mut() called before init()");
    return &instance;
}

pub inline fn getCurrentLayout() u8 {
    if (core.isModelReady()) return state().viewParamsConst().kind;
    if (comptime !build_options.has_tiling) return port.default_kind;
    return defaultIndexForLayoutName(core.getState().config.tiling.defaultLayout());
}

pub inline fn getCurrentVariantIdx() usize {
    return @intCast(state().viewParamsConst().variant_idx);
}

/// Resolves a config layout name to a registry index, collapsing to
/// `port.default_kind` when the name does not resolve (loudly).
pub fn defaultIndexForLayoutName(name: []const u8) u8 {
    if (comptime !build_options.has_tiling) return port.default_kind;
    return port.kindFallingBack(&layout, name, port.default_kind);
}

var g_sink: xcb_sink.XcbSink = undefined;

/// The shared XCB sink for grab-free wire-write paths.
pub inline fn syncSink() sink.Sink {
    return (&g_sink).sink();
}

var g_ctx: reconcile.Ctx = undefined;

/// Builds the per-retile Ctx from live state. Only valid after init().
fn ctx() *reconcile.Ctx {
    // Inside a server grab the ctx belongs to the operation that took the grab:
    // rebuilding it would recompute workarea/bar_win under a committed body and
    // re-run pre-reconcile duties after geometry was applied.
    assertGrab(grab_depth == 0);
    const cs = core.getState();
    const m = state();
    const screen_h = cs.screen.height_in_pixels;
    const env: port.Env = if (comptime !build_options.has_tiling) .{
        .margins = .{ .gap = 0, .border = 0 },
        .min_dim = types.default_min_window_dim,
        .primary_on_right = false,
    } else .{
        .margins = .{
            .gap = scaling.scaleBorderWidth(cs.config.tiling.gap_width, screen_h),
            .border = core.borderWidth(),
        },
        .min_dim = cs.config.tiling.min_window_dim,
        .primary_on_right = cs.config.tiling.master_side == .right,
    };
    g_ctx = .{
        .sink = syncSink(),
        .screen = .{ .x = 0, .y = 0, .width = cs.screen.width_in_pixels, .height = screen_h },
        .workarea = usable_area.workArea(cs.screen),
        .env = env,
        .color_of = window.borderColorOf,
        .bar_win = usable_area.mappedSurfaceWindow(),
        // Resolved once here through the same provider the bar reads.
        .layout_active = layout.status(m.viewParamsConst().kind).active,
    };
    return &g_ctx;
}

/// Scroll viewport duties applied at the single reconcile choke point via the
/// active provider's preReconcile hook.
fn preReconcileDuties() void {
    if (layout.count == 0) return;
    // Internal choke point: writes through window_state_ops.applyViewParamsDelta.
    const ws = instance.current;
    const p = instance.viewParamsConst().*;
    const n = model_mod.tiledCountOnWs(&instance, ws);
    const wa = usable_area.workArea(core.getState().screen);
    const next = layout.preReconcile(p.kind, p, n, wa.width) orelse return;
    window_state_ops.applyViewParamsDelta(&instance, next);
}

/// The ctx of the grab currently in flight, for a hook that must queue writes
/// into somebody else's atomic bracket. Asserts a grab IS held and deliberately
/// does NOT run pre-reconcile duties.
pub fn currentCtx() *reconcile.Ctx {
    assertGrab(grab_depth > 0);
    return &g_ctx;
}

/// Nesting depth of the server grab. `XGrabServer` is NOT reentrant: a nested
/// grab followed by an ungrab would release the OUTER grab too.
var grab_depth: u32 = 0;

inline fn assertGrab(cond: bool) void {
    if (comptime build_options.strict_grabs) {
        if (!cond) std.debug.panic("grab-depth invariant violated (pipeline)", .{});
    }
}

/// Server-grab ownership as a token: taking it grabs, dropping it ungrabs AND
/// flushes. The ctx is built when the grab is taken, so every wire write and
/// reconcile inside the bracket is computed against one ctx.
pub const ScopedGrab = struct {
    c: ?*reconcile.Ctx,
    s: sink.Sink,

    /// Releases the grab and flushes. Panics on double release.
    pub fn deinit(self: ScopedGrab) void {
        if (grab_depth == 0) @panic("ScopedGrab.deinit: grab already released");
        grab_depth -= 1;
        self.s.ungrabAndFlush();
    }

    /// Flushless reconcile inside this bracket, against this token's ctx.
    pub fn reconcileNow(self: ScopedGrab, o: reconcile.Opts) void {
        const c = self.c orelse
            @panic("ScopedGrab.reconcileNow: token has no reconcile ctx (use grabScoped)");
        // Refresh screen-derived fields from live state immediately before geometry
        // is emitted: a surface can change what it claims while the grab is held.
        c.workarea = usable_area.workArea(core.getState().screen);
        c.bar_win = usable_area.mappedSurfaceWindow();
        reconcile.run(&instance, c, o);
        model_mod.debugCheckInvariants(&instance);
    }
};

/// Takes the server grab, building the reconcile ctx first.
pub fn grabScoped() ScopedGrab {
    assertGrab(grab_depth == 0);
    preReconcileDuties();
    const c = ctx();
    const s = syncSink();
    s.grabServer();
    grab_depth += 1;
    return .{ .c = c, .s = s };
}

/// Takes the server grab WITHOUT a reconcile ctx, for atomic wire writes with
/// no geometry pass (the bar config reload).
pub fn grabOnly() ScopedGrab {
    assertGrab(grab_depth == 0);
    const s = syncSink();
    s.grabServer();
    grab_depth += 1;
    return .{ .c = null, .s = s };
}

const retile_prof = profile.WindowedProfiler(
    build_options.profile_key,
    "[RETILE_PROF] last {} grab-retiles: avg={d:.0}ns min={d}ns max={d}ns",
    std.log.info,
);

/// The default reconcile entry: bump the WINDOW fact first, then reconcile
/// under a fresh server grab with the given opts.
pub inline fn reconcileGrab(o: reconcile.Opts) void {
    core.window.bump();
    const t0: i128 = if (retile_prof.enabled) core.monotonicNs() else 0;
    defer if (retile_prof.enabled) retile_prof.note(core.monotonicNs() - t0);
    const g = grabScoped();
    defer g.deinit();
    g.reconcileNow(o);
}

pub const FocusOrder = enum { before, after };

/// Grab server, run the focus transition, reconcile, then ungrabAndFlush.
/// `duty` runs inside the grab after focus and before reconcile on `.before`.
/// Deliberately does NOT bump the window fact.
pub inline fn reconcileGrabFocus(
    o: reconcile.Opts,
    t: focus.FocusTransition,
    order: FocusOrder,
    duty: ?*const fn () void,
) void {
    if (order == .after and duty != null)
        @panic("reconcileGrabFocus: duty is only supported with FocusOrder.before");
    const g = grabScoped();
    defer g.deinit();
    if (order == .before) {
        focus.applyPendingFocus(t);
        if (duty) |d| d();
    }
    g.reconcileNow(o);
    if (order == .after) focus.applyPendingFocus(t);
}
