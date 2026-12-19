//! Shared bar vocabulary and segment-binding builder: Frame/DrawCtx types,
//! registry/probe helpers, width-state cache, and `module`/draw helpers. Not
//! itself a segment module (outside the scanned `modules/` directory).

const std = @import("std");
const core = @import("core");

const drawing = @import("drawing");
const vocab = @import("vocab");
const types = @import("types");
const bar_config = @import("bar.config");
const contract = @import("bar.contract");
const dispatch = @import("contract_dispatch");
const model = @import("model");

/// Service handles passed to mechanism segments at init.
pub const BarHandlers = contract.BarHandlers;

/// Per-frame workspace facts (contract type alias).
pub const Frame = contract.Frame;

/// Minimized-state service exposed through DrawCtx (type-free contract).
pub const MinimizedApi = struct {
    collect: ?*const fn (
        m: *const anyopaque,
        set: *std.AutoHashMapUnmanaged(u32, void),
        allocator: std.mem.Allocator,
    ) void = null,
};

/// Casts opaque contract DrawCtx to concrete DrawCtx.
pub inline fn castDraw(ctx: *contract.DrawCtx) *DrawCtx {
    return @ptrCast(@alignCast(ctx));
}

/// Per-frame draw scratch shared by segments; X-free fields exposed via `drawEnv`.
pub const DrawCtx = struct {
    dc: *drawing.DrawContext,
    config: *const bar_config.Config,
    height: u16,
    conn: core.Connection,
    allocator: std.mem.Allocator,

    /// Reserved row width for the segment currently being drawn.
    width: u16 = 0,

    /// Configured segment name (empty if not drawing a specific segment).
    name: []const u8 = "",

    /// Title addon's minimized-state service.
    minimized_api: MinimizedApi = .{},

    frame: Frame,

    // Title snapshot filled each frame.
    focused_window: ?u32 = null,
    current_ws_entries: []const vocab.TitleEntry = &.{},
    minimized_set: *const std.AutoHashMapUnmanaged(u32, void) = &.{},

    /// Projects X-free fields into the contract type.
    pub fn drawEnv(self: *const DrawCtx) contract.DrawEnv {
        return .{
            .config = self.config,
            .height = self.height,
            .allocator = self.allocator,
            .width = self.width,
            .name = self.name,
            .frame = self.frame,
        };
    }

    /// Title renderer context; start_x/width are the segment's box.
    pub fn titleRenderContext(self: *const DrawCtx, start_x: u16, width: u16) vocab.TitleRenderContext {
        return .{
            .dc = self.dc,
            .config = self.config,
            .height = self.height,
            .start_x = start_x,
            .width = width,
        };
    }

    /// Title renderer snapshot.
    pub fn titleSnapshot(self: *const DrawCtx) vocab.TitleSnapshot {
        return .{
            .focused_window = self.focused_window,
            .entries = self.current_ws_entries,
            .minimized_set = self.minimized_set,
        };
    }
};

/// Minimum reserved row width for the title segment.
pub const title_min_width: u16 = 100;

/// Split-view window cap (shared by batch, scratch, and title gather).
pub const max_visible_windows = model.max_tiled_windows;

/// Off-screen sentinel geometry (minimized/never-placed tiles still paint).
pub const offscreen_rect: model.Rect = .{
    .x = std.math.maxInt(i16),
    .y = std.math.maxInt(i16),
    .width = 0,
    .height = 0,
};

/// Dirty-source selector matching `contract.DirtySources` field names.
pub const DirtySourcesSource = std.meta.FieldEnum(contract.DirtySources);

/// True when `sources` has the `source` bit set.
pub fn hasSource(sources: contract.DirtySources, source: DirtySourcesSource) bool {
    return switch (source) {
        inline else => |s| @field(sources, @tagName(s)),
    };
}

/// Resolves a segment name to its registry index.
fn idByName(modules: []const contract.Segment, name: []const u8) ?usize {
    for (modules, 0..) |m, i| {
        if (std.mem.eql(u8, m.name, name)) return i;
    }
    return null;
}

/// Generated segment registry.
const bar_mods = @import("bar_modules").modules;

/// Registry index for `name`, or null.
pub inline fn segId(name: []const u8) ?usize {
    return idByName(&bar_mods, name);
}

/// Whether any segment is registered (guards indexing the empty registry).
pub inline fn hasRegisteredSegments() bool {
    return comptime bar_mods.len != 0;
}

/// Registry indices whose capability field `name` is set, in registry order.
/// Capability is a typed FieldEnum so rename/typo is a compile error.
pub fn findAllByCapability(
    comptime modules: []const contract.Segment,
    comptime name: std.meta.FieldEnum(contract.Segment),
) []const usize {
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

/// Comptime capability role sets: center-slot and self-ticking segments.
pub const center_slot_ids: []const usize = findAllByCapability(&bar_mods, .center_slot);
pub const self_ticking_ids: []const usize = findAllByCapability(&bar_mods, .self_ticking);

/// Index of registry id within role set, or null.
pub fn roleIndexOf(id: ?usize, comptime ids: []const usize) ?usize {
    const i = id orelse return null;
    inline for (ids, 0..) |rid, j| {
        if (i == rid) return j;
    }
    return null;
}

/// Whether registry id is in the role set.
pub fn isRole(id: ?usize, comptime ids: []const usize) bool {
    return roleIndexOf(id, ids) != null;
}

/// Segment's reserved width via its naturalWidth hook, or 0.
pub fn naturalWidthOf(id: ?usize, frame: *const Frame, clock_width: u16) u16 {
    if (comptime !hasRegisteredSegments()) return 0;
    const i = id orelse return 0;
    if (bar_mods[i].naturalWidth) |nw| return nw(frame, clock_width);
    return 0;
}
/// Whole segment registry as a slice.
pub inline fn all() []const contract.Segment {
    return &bar_mods;
}

/// Registry entry at a resolved id.
pub inline fn segmentAt(id: usize) *const contract.Segment {
    if (comptime !hasRegisteredSegments()) unreachable;
    return &bar_mods[id];
}

/// Runs a void hook over every registered segment.
pub fn runVoidHook(comptime hook: std.meta.FieldEnum(contract.Segment)) void {
    dispatch.callAll(contract.Segment, bar_mods[0..], hook, .{});
}

/// True when any segment's hook returns true (short-circuit).
pub fn anyBoolHook(comptime hook: std.meta.FieldEnum(contract.Segment), args: anytype) bool {
    for (bar_mods) |seg| if (@field(seg, @tagName(hook))) |f| if (@call(.auto, f, args)) return true;
    return false;
}

/// Calls every probe, reporting true ones via `on_pending(ctx, index)`;
/// never short-circuits so later pending requests are not stranded.
pub fn foldProbes(
    ctx: anytype,
    probes: []const ?*const fn () bool,
    comptime on_pending: fn (@TypeOf(ctx), usize) void,
) bool {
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

/// Per-module width cache; `tag` gives each module distinct state.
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
        /// Records measured width; change raises a relayout request.
        pub fn store(new_width: u16) void {
            if (new_width != cached) redraw_pending = true;
            cached = new_width;
        }
        /// Clears cached measurement and pending request.
        pub fn invalidate() void {
            cached = 0;
            redraw_pending = false;
        }
        /// Default naturalWidth: the last drawn width.
        pub fn naturalWidth(_: *const contract.Frame, _: u16) u16 {
            return cached;
        }
        /// Measured width, or `probe` until first paint (`0` means unpainted).
        pub fn resolved(probe: u16) u16 {
            return if (cached != 0) cached else probe;
        }
        /// Raw last-painted width (0 when never painted).
        pub fn measured() u16 {
            return cached;
        }
    };
}

/// Post-draw width report; true when something was painted (zero width still
/// consumes the reserved slot). Pure so it is testable headlessly.
pub fn finishDraw(seg: *const contract.Segment, painted: contract.Painted) bool {
    if (seg.onPainted) |sink| sink(painted.width);
    return painted.width != 0;
}

/// Draws one padded segment; empty text paints nothing with zero width.
/// Width is reported back by the bar through `onPainted`.
pub fn drawAndStore(
    comptime name: []const u8,
    dc: *drawing.DrawContext,
    config: *const bar_config.Config,
    height: u16,
    start_x: u16,
    text: []const u8,
) !contract.Painted {
    var end_x = start_x;
    if (text.len != 0) {
        end_x = try drawing.drawPaddedSegment(dc, config, height, start_x, name, text, null, config.segmentProps(name));
    }
    return contract.Painted.span(start_x, end_x);
}

const NaturalWidth = *const fn (*const contract.Frame, u16) u16;
const OnClick = *const fn (*const contract.ClickCtx) bool;

/// How a slot's width behaves over its lifetime.
const SlotMode = enum {
    /// Measured; width change requests relayout in the same batch.
    measured_relayout,
    /// Measured; no relayout request (width changes only on reload).
    measured_no_relayout,
    /// Module measures its own width (e.g. clock); no report/request.
    self_measured,
    /// No width participation (overlay segments).
    unmeasured,
};

/// Optional segment hook bindings; unset fields keep contract defaults.
const Opts = struct {
    /// How this slot's width behaves; see SlotMode.
    mode: SlotMode = .measured_no_relayout,
    self_ticking: bool = false,
    center_slot: bool = false,
    /// Fact revisions that repaint this segment.
    dirty_sources: contract.DirtySources = .{},
    needsRepaint: ?*const fn () bool = null,
    clickable: bool = true,
    init: ?*const fn (std.mem.Allocator, *const contract.Connection, ?*const BarHandlers) anyerror!void = null,
    deinit: ?*const fn (std.mem.Allocator) void = null,
    pollTimeoutMs: ?*const fn () i32 = null,
    onPollWakeup: ?*const fn () void = null,
    secondsElapsed: ?*const fn ([]const u8) bool = null,
    onBarShown: ?*const fn () void = null,
    /// Uniform invalidate hook on bar (re)creation.
    invalidate: ?*const fn () void = null,
    invalidateReloadCaches: ?*const fn () void = null,
    /// Raw redraw-request walker; overrides mode-derived behavior.
    consumeRedrawRequest: ?*const fn () bool = null,
    handleKeypress: ?*const fn (*const contract.KeyPress, ?*const types.Action) bool = null,
    measureString: ?*const fn () []const u8 = null,
    /// Reserved width probe; default depends on mode/measureString.
    natural_width: ?NaturalWidth = null,
    on_click: ?OnClick = null,
    overlay: ?contract.BarOverlay = null,
};

/// Adapts a module draw function to the contract hook (three supported shapes).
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

/// Click adapter: step integer direction, then redraw.
fn clickHook(comptime action: anytype) OnClick {
    return struct {
        fn f(ctx: *const contract.ClickCtx) bool {
            action(if (ctx.is_left) 1 else -1);
            ctx.redraw();
            return true;
        }
    }.f;
}

/// naturalWidth passthrough: reserve the bar's passed clock width.
fn passthroughWidth(_: *const contract.Frame, clock_width: u16) u16 {
    return clock_width;
}

/// Builds the Segment binding for a bar module from draw/action/opts.
pub fn module(
    comptime name: []const u8,
    comptime draw: anytype,
    comptime action: anytype,
    comptime opts: Opts,
) contract.Segment {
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
        .measured_relayout, .measured_no_relayout => opts.natural_width orelse
            (if (opts.measureString != null) passthroughWidth else W.naturalWidth),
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
