const std = @import("std");
const model = @import("model");
const window_state_ops = @import("window_state_ops");

const core = @import("core");
const reconcile = @import("reconcile");
const sinkmod = @import("sink");
const test_sink = @import("test_sink");
/// Standard 800x600 test geometry (screen == workarea), shared by the sync
/// and tiling fixtures so no caller threads it through every init.
pub const std_wa: model.Rect = .{ .x = 0, .y = 0, .width = 800, .height = 600 };

const window_modules = @import("window_modules").modules;

/// Re-arms every stateful window-module store before a model fixture is built.
/// Each module opts in by exposing `resetForTests` in its `WindowModule`
/// declaration, so adding a stateful module needs no central list here.
/// `init()`/`deinit()` on these stores are idempotent clears; calling this
/// redundantly is harmless, and absent modules are simply not in the registry.
fn testReset() void {
    inline for (window_modules) |module| {
        if (module.resetForTests) |reset| reset();
    }
}

/// The ONE fixture entry: a fresh model on deterministically re-armed
/// process-global module stores.
///
/// Reset is the default; the bare path (`makeBareModel`) is the one a test
/// must ask for by name.
pub fn makeModel() model.Model {
    testReset();
    return .{};
}

/// A fresh model with the module stores left ALONE.
///
/// Only for the latency files, and the reason is measurement hygiene rather
/// than correctness: `testReset` frees and re-allocates the module stores, and
/// doing that between bench iterations churns the allocator and the cache
/// lines the next timed region is about to read, which is exactly the noise a
/// latency benchmark exists to avoid. Correctness tests must use `makeModel`.
pub fn makeBareModel() model.Model {
    return .{};
}

pub fn regCur(m: *model.Model, win: model.WindowId) void {
    window_state_ops.register(m, win, null) catch unreachable;
}

/// Shared tiled-order expectation: `ws`'s ordered ids equal `expected`
/// exactly. The one copy across the model/fullscreen/minimize fixtures.
pub fn expectOrder(m: *const model.Model, ws: model.WSId, expected: []const model.WindowId) !void {
    try std.testing.expectEqualSlices(model.WindowId, expected, m.ws[ws.index].tiled_order.constSlice());
}

/// Floating-anchor window, the shape most store.put fixtures use.
pub fn addFloating(m: *model.Model, win: model.WindowId, r: model.Rect) !void {
    _ = try m.store.put(win, .{
        .mask = model.bit(model.WSId.fromIndex(0)),
        .anchor = .{ .floating = r },
    });
}

/// Registers a contiguous window-id run starting at `base` and returns the
/// ids for fixtures that need them.
pub fn registerRange(m: *model.Model, comptime n: usize, base: u32) [n]model.WindowId {
    var wins: [n]model.WindowId = undefined;
    for (&wins, 0..) |*w, i| {
        w.* = @intCast(base + @as(u32, @intCast(i)));
        regCur(m, w.*);
    }
    return wins;
}

pub fn colorOfFocused(win: model.WindowId, m: *const model.Model) u32 {
    return if (m.focused == win) 1 else 0;
}

/// Shared golden-sequence border-pixel convention: the sync and query
/// fixtures assert these exact focused/unfocused values, so they live here
/// as the single source instead of a per-file duplicate.
pub const focused_pixel: u32 = 100;
pub const unfocused_pixel: u32 = 200;

/// Configured border width the sync fixture sends on the wire (cfg_bw).
pub const cfg_bw: u16 = 2;

/// Golden-sequence border-color callback: bright border when focused, dim
/// otherwise. Shared by the sync/query fixtures (latency benches use the
/// cheaper colorOfFocused instead).
pub fn testColor(win: model.WindowId, m: *const model.Model) u32 {
    return if (m.focused == win) focused_pixel else unfocused_pixel;
}

pub fn makeCtx(
    sink: sinkmod.Sink,
    color_of: *const fn (model.WindowId, *const model.Model) u32,
    screen: model.Rect,
) reconcile.Ctx {
    return .{
        .sink = sink,
        .screen = screen,
        .workarea = screen,
        .color_of = color_of,
        .env = std_env,
    };
}

/// Warms the sync ledger with one steady-state reconcile, then times `iterations`
/// reconciles and returns nanoseconds per reconcile. Shared by the latency
/// benchmarks (the identical warm+bench pattern in the latency tests).
pub fn benchReconcile(m: *model.Model, iterations: usize) f64 {
    var warm = test_sink.TestSink(.category){};
    var warm_ctx = makeCtx(warm.sink(), colorOfFocused, std_wa);
    reconcile.run(m, &warm_ctx, .{});
    var bench = test_sink.TestSink(.category){};
    var bench_ctx = makeCtx(bench.sink(), colorOfFocused, std_wa);
    const t0 = core.monotonicNs();
    for (0..iterations) |_| reconcile.run(m, &bench_ctx, .{});
    return @as(f64, @floatFromInt(core.monotonicNs() - t0)) / @as(f64, @floatFromInt(iterations));
}

/// Standard test margin/min_dim tuning shared by the sync/tiling fixtures.
pub const std_env: @FieldType(reconcile.Ctx, "env") = .{
    .margins = .{ .gap = 8, .border = 2 },
    .min_dim = 50,
};

/// Canonical config-order layout cycle used by the model, tiling, and window
/// fixtures. Single source of truth so the test layouts list can't drift from
/// the config's accepted set (src/config/config.zig canonical layout names).
pub const std_layout_names = [_][]const u8{ "master", "monocle", "grid", "fibonacci", "leaf", "scroll" };
