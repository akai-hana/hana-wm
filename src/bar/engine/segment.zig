//! Shared bar vocabulary and segment-binding builder: Frame/DrawCtx types, registry lookups, capability queries, and lifecycle hooks.

const std = @import("std");
const core = @import("core");

const drawing = @import("drawing");
const vocab = @import("vocab");
const types = @import("types");
const bar_config = @import("bar.config");
const contract = @import("bar.contract");
const model = @import("model");

pub const BarHandlers = contract.BarHandlers;

pub const Frame = contract.Frame;

pub const MinimizedApi = struct { collect: ?*const fn (m: *const anyopaque, set: *std.AutoHashMapUnmanaged(u32, void), allocator: std.mem.Allocator) void = null };

pub inline fn castDraw(ctx: *contract.DrawCtx) *DrawCtx {
    return @ptrCast(@alignCast(ctx));
}

pub const DrawCtx = struct {
    dc: *drawing.DrawContext,
    config: *const bar_config.Config,
    height: u16,
    conn: core.Connection,
    allocator: std.mem.Allocator,

    width: u16 = 0,

    name: []const u8 = "",

    minimized_api: MinimizedApi = .{},

    frame: Frame,

    // Title snapshot filled each frame.
    focused_window: ?u32 = null,
    current_ws_entries: []const vocab.TitleEntry = &.{},
    minimized_set: *const std.AutoHashMapUnmanaged(u32, void) = &.{},

    pub fn titleRenderContext(self: *const DrawCtx, start_x: u16, width: u16) vocab.TitleRenderContext {
        return .{ .dc = self.dc, .config = self.config, .height = self.height, .start_x = start_x, .width = width };
    }

    pub fn titleSnapshot(self: *const DrawCtx) vocab.TitleSnapshot {
        return .{ .focused_window = self.focused_window, .entries = self.current_ws_entries, .minimized_set = self.minimized_set };
    }
};

pub const title_min_width: u16 = 100;

pub const max_visible_windows = model.max_tiled_windows;

pub const offscreen_rect: model.Rect = .{ .x = std.math.maxInt(i16), .y = std.math.maxInt(i16), .width = 0, .height = 0 };

pub const DirtySourcesSource = std.meta.FieldEnum(contract.DirtySources);

pub fn hasSource(sources: contract.DirtySources, source: DirtySourcesSource) bool {
    return switch (source) {
        inline else => |s| @field(sources, @tagName(s)),
    };
}

fn idByName(modules: []const contract.Segment, name: []const u8) ?usize {
    for (modules, 0..) |m, i| {
        if (std.mem.eql(u8, m.name, name)) return i;
    }
    return null;
}

const bar_mods = @import("bar_modules").modules;

pub inline fn segId(name: []const u8) ?usize {
    return idByName(&bar_mods, name);
}

pub inline fn hasRegisteredSegments() bool {
    return comptime bar_mods.len != 0;
}

pub fn findAllByCapability(comptime modules: []const contract.Segment, comptime name: std.meta.FieldEnum(contract.Segment)) []const usize {
    const tag = @tagName(name);
    // Build one fixed-size comptime array.
    const ids = comptime blk: {
        var count: usize = 0;
        for (modules) |m| if (@field(m, tag)) {
            count += 1;
        };
        var arr: [count]usize = undefined;
        var n: usize = 0;
        for (modules, 0..) |m, idx| if (@field(m, tag)) {
            arr[n] = idx;
            n += 1;
        };
        break :blk arr;
    };
    return &ids;
}

pub const center_slot_ids: []const usize = findAllByCapability(&bar_mods, .center_slot);
pub const self_ticking_ids: []const usize = findAllByCapability(&bar_mods, .self_ticking);

pub fn roleIndexOf(id: ?usize, comptime ids: []const usize) ?usize {
    const i = id orelse return null;
    inline for (ids, 0..) |rid, j| {
        if (i == rid) return j;
    }
    return null;
}

pub fn isRole(id: ?usize, comptime ids: []const usize) bool {
    return roleIndexOf(id, ids) != null;
}

pub fn naturalWidthOf(id: ?usize, frame: *const Frame, clock_width: u16) u16 {
    if (comptime !hasRegisteredSegments()) return 0;
    const i = id orelse return 0;
    if (bar_mods[i].naturalWidth) |nw| return nw(frame, clock_width);
    return 0;
}
pub inline fn all() []const contract.Segment {
    return &bar_mods;
}

pub inline fn segmentAt(id: usize) *const contract.Segment {
    if (comptime !hasRegisteredSegments()) @panic("segmentAt called without registered bar segments");
    return &bar_mods[id];
}

pub fn runVoidHook(comptime hook: std.meta.FieldEnum(contract.Segment)) void {
    for (&bar_mods) |*seg| if (@field(seg.*, @tagName(hook))) |f| @call(.auto, f, .{});
}

pub fn anyBoolHook(comptime hook: std.meta.FieldEnum(contract.Segment), args: anytype) bool {
    for (bar_mods) |seg| if (@field(seg, @tagName(hook))) |f| if (@call(.auto, f, args)) return true;
    return false;
}

pub fn foldProbes(ctx: anytype, probes: []const ?*const fn () bool, comptime on_pending: fn (@TypeOf(ctx), usize) void) bool {
    var any = false;
    for (probes, 0..) |p, i| {
        if (p) |f| {
            if (f()) {
                any = true;
                on_pending(ctx, i);
            }
        }
    }
    return any;
}

pub fn widthState(comptime tag: []const u8) type {
    return struct {
        var cached: u16 = 0;
        var redraw_pending: bool = false;
        const _ = tag;

        pub fn consumeRedrawRequest() bool {
            const pending = redraw_pending;
            redraw_pending = false;
            return pending;
        }
        pub fn store(new_width: u16) void {
            if (new_width != cached) redraw_pending = true;
            cached = new_width;
        }
        pub fn invalidate() void {
            cached = 0;
            redraw_pending = false;
        }
        pub fn naturalWidth(_: *const contract.Frame, _: u16) u16 {
            return cached;
        }
        pub fn resolved(probe: u16) u16 {
            return if (cached != 0) cached else probe;
        }
        pub fn measured() u16 {
            return cached;
        }
    };
}

pub fn finishDraw(seg: *const contract.Segment, painted: contract.Painted) bool {
    if (seg.onPainted) |sink| sink(painted.width);
    return painted.width != 0;
}

pub fn drawAndStore(comptime name: []const u8, dc: *drawing.DrawContext, config: *const bar_config.Config, height: u16, start_x: u16, text: []const u8) !contract.Painted {
    var end_x = start_x;
    if (text.len != 0) end_x = try drawing.drawPaddedSegment(dc, config, height, start_x, name, text, null, config.segmentProps(name));
    return contract.Painted.span(start_x, end_x);
}

const NaturalWidth = *const fn (*const contract.Frame, u16) u16;
const OnClick = *const fn (*const contract.ClickCtx) bool;

const SlotMode = enum { measured_relayout, measured_no_relayout, self_measured, unmeasured };

const Opts = struct { mode: SlotMode = .measured_no_relayout, self_ticking: bool = false, center_slot: bool = false, dirty_sources: contract.DirtySources = .{}, needsRepaint: ?*const fn () bool = null, clickable: bool = true, init: ?*const fn (std.mem.Allocator, *const contract.Connection, ?*const BarHandlers) anyerror!void = null, deinit: ?*const fn (std.mem.Allocator) void = null, pollTimeoutMs: ?*const fn () i32 = null, onPollWakeup: ?*const fn () void = null, secondsElapsed: ?*const fn ([]const u8) bool = null, onBarShown: ?*const fn () void = null, invalidate: ?*const fn () void = null, invalidateReloadCaches: ?*const fn () void = null, consumeRedrawRequest: ?*const fn () bool = null, handleKeypress: ?*const fn (*const contract.KeyPress, ?*const types.Action) bool = null, measureString: ?*const fn () []const u8 = null, natural_width: ?NaturalWidth = null, on_click: ?OnClick = null, overlay: ?contract.BarOverlay = null };

fn drawHook(comptime draw: anytype) *const fn (*contract.DrawCtx, u16) anyerror!contract.Painted {
    const info = @typeInfo(@TypeOf(draw)).@"fn";
    return struct {
        fn f(ctx: *contract.DrawCtx, x: u16) !contract.Painted {
            const c = castDraw(ctx);
            if (comptime info.param_types.len == 4) return draw(c.dc, c.config, c.height, x);
            if (comptime info.param_types[0].? == *contract.DrawCtx) return draw(ctx, x);
            return draw(c, x);
        }
    }.f;
}

fn clickHook(comptime action: anytype) OnClick {
    return struct {
        fn f(ctx: *const contract.ClickCtx) bool {
            action(if (ctx.is_left) 1 else -1);
            ctx.redraw();
            return true;
        }
    }.f;
}

fn passthroughWidth(_: *const contract.Frame, clock_width: u16) u16 {
    return clock_width;
}

pub fn module(comptime name: []const u8, comptime draw: anytype, comptime action: anytype, comptime opts: Opts) contract.Segment {
    const W = widthState(name);
    // self_measured needs a reservation source or it reserves zero forever.
    comptime {
        if (opts.mode == .self_measured and opts.natural_width == null and opts.measureString == null)
            @compileError("segment '" ++ name ++ "' is .self_measured and must supply .natural_width or .measureString");
    }
    const natural_width: ?NaturalWidth = switch (opts.mode) {
        // Only an explicit probe participates.
        .unmeasured => opts.natural_width,
        .self_measured => opts.natural_width orelse passthroughWidth,
        .measured_relayout, .measured_no_relayout => opts.natural_width orelse (if (opts.measureString != null) passthroughWidth else W.naturalWidth),
    };
    return .{
        .name = name,
        .self_ticking = opts.self_ticking,
        .center_slot = opts.center_slot,
        .dirty_sources = opts.dirty_sources,
        .needsRepaint = opts.needsRepaint,
        .clickable = opts.clickable,
        .init = opts.init,
        .deinit = opts.deinit,
        .pollTimeoutMs = opts.pollTimeoutMs,
        .onPollWakeup = opts.onPollWakeup,
        .secondsElapsed = opts.secondsElapsed,
        .onBarShown = opts.onBarShown,
        .invalidate = opts.invalidate,
        .invalidateReloadCaches = opts.invalidateReloadCaches,
        // Raw walker overrides mode-derived request path.
        .consumeRedrawRequest = if (opts.consumeRedrawRequest) |c| c else switch (opts.mode) {
            .measured_relayout => W.consumeRedrawRequest,
            else => null,
        },
        .handleKeypress = opts.handleKeypress,
        .measureString = opts.measureString,
        .naturalWidth = natural_width,
        .draw = drawHook(draw),
        // Width report lands in this module's width state.
        .onPainted = switch (opts.mode) {
            .measured_relayout, .measured_no_relayout => W.store,
            .self_measured, .unmeasured => null,
        },
        .overlay = opts.overlay,
        // Explicit click wins; otherwise direction adapter if action is non-null.
        .onClick = if (opts.on_click) |oc| oc else if (@TypeOf(action) == @TypeOf(null)) null else clickHook(action),
    };
}
