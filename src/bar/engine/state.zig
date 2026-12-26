//! The bar's live state: the `State` value plus the `Bar`/`gBar` handle. Lives in one place so render, wire, and segment modules share it without cycles.

const std = @import("std");
const core = @import("core");
const bar_config = @import("bar.config");
const query = @import("query");
const model = @import("model");
const drawing = @import("drawing");
const segmod = @import("segment");
const vocab = @import("vocab");
const barwin = @import("win");
const render = @import("render");

// The capability sets live in segment.zig (their one home); these aliases
// keep state's remaining reader (`title_id`) unqualified.
const self_ticking_ids = segmod.self_ticking_ids;
const center_slot_ids = segmod.center_slot_ids;

pub const title_id: ?usize = if (center_slot_ids.len != 0) center_slot_ids[0] else null;

pub const draw_fail_log_interval_ms: i64 = 10_000;

pub fn failLogDue(stamp: *i64, now: i64, interval_ms: i64) bool {
    if (stamp.* != 0 and now - stamp.* < interval_ms) return false;
    stamp.* = now;
    return true;
}

pub const Bar = struct { state: ?*State = null, prompt_forced_visible: bool = false };

pub var gBar: Bar = .{};
const WindowCtx = struct {
    conn: core.Connection,
    win_id: u32,
    colormap: u32,

    pub fn deinit(self: *WindowCtx) void {
        barwin.destroyBarWindow(self.conn, self.win_id, self.colormap);
    }
};

pub inline fn renderBar() *const bar_config.Config {
    return &core.getState().config.bar;
}

const RenderCtx = struct { dc: *drawing.DrawContext, width: u16, height: u16, allocator: std.mem.Allocator };

pub const max_frame_windows: usize = segmod.max_visible_windows;

pub const max_click_bounds: usize = segmod.all().len;

pub const SegBound = struct {
    id: usize,
    x: u16,
    w: u16,
    gen: u64 = 0,

    pub inline fn contains(self: SegBound, px: u16) bool {
        // Widen before adding: a pathological segment width near maxInt(u16)
        // would otherwise wrap the exclusive upper bound.
        return px >= self.x and @as(u32, px) < @as(u32, self.x) + self.w;
    }
};

const Visibility = struct { shown: bool = true, preferred: bool = true };

const Dirty = struct { flag: bool = false, segments: [segmod.all().len]bool = @splat(true), span_x: u16 = 0, span_w: u16 = 0 };

const SelfTickerScope = struct { x: u16 = 0, width: u16 = 0, valid: bool = false, gen: u64 = 0 };

pub const Clock = struct { width: u16 = 0, segs: [self_ticking_ids.len]SelfTickerScope = @splat(.{}) };

const Clicks = struct { bounds: [max_click_bounds]SegBound = undefined, len: usize = 0 };

const FrameState = struct {
    frame: segmod.Frame = .{},
    ws_has_windows: [model.max_workspaces]bool = @splat(false),
    entries: [max_frame_windows]vocab.TitleEntry = undefined,
    entries_len: usize = 0,
    last_ctx: segmod.DrawCtx = undefined,
    ctx_valid: bool = false,
};

const TitleScratch = struct { minimized: std.AutoHashMapUnmanaged(u32, void) = .{}, minimized_api: segmod.MinimizedApi = .{} };

const Facts = struct { focus_rev: u32 = std.math.maxInt(u32), window_rev: u32 = std.math.maxInt(u32), layout_rev: u32 = std.math.maxInt(u32), fullscreen_rev: u32 = std.math.maxInt(u32), drag_holds_bar: bool = false };
pub const State = struct {
    win: WindowCtx,
    render: RenderCtx,

    snapshot: [model.store_capacity]query.Entry = undefined,

    vis: Visibility = .{},
    dirty: Dirty = .{},
    owed_redraw: bool = false,
    draw_fail_log_ms: [segmod.all().len + 1]i64 = @splat(0),
    layout_gen: u64 = 0,
    clock: Clock = .{},
    clicks: Clicks = .{},
    drag_segment: ?usize = null,
    drag_inside_bar: bool = false,
    scroll_segment: ?usize = null,
    syncDragVisibility: ?*const fn () void = null,
    frame: FrameState = .{},
    title_data: TitleScratch = .{},
    facts: Facts = .{},

    pub fn init(allocator: std.mem.Allocator, conn: core.Connection, win_id: u32, colormap: u32, width: u16, height: u16, dc: *drawing.DrawContext, config: bar_config.Config) !*State {
        const s = try allocator.create(State);
        // Styled, matching the draw's own probe, so the reservation and the
        // paint agree for a [bar.properties]-styled clock.
        const clock_width = render.mergedClockWidth(dc, &config, height, drawing.DrawContext.measureTextWidthStyled);
        s.* = .{ .win = .{ .conn = conn, .win_id = win_id, .colormap = colormap }, .render = .{ .dc = dc, .width = width, .height = height, .allocator = allocator }, .clock = .{ .width = clock_width } };
        // Partial-failure mirror of deinit(); the caller's errdefers own the
        // window+colormap and the dc.
        errdefer {
            s.title_data.minimized.deinit(allocator);
            allocator.destroy(s);
        }
        // Width caches for size-varying segments reset per bar creation through
        // their uniform invalidate hook (tags/workspaces, slider). Layout,
        // variants and systatus keep their last measured width so a re-measure
        // never reserves 0 on the first layout; polled slots still disarm.
        segmod.runVoidHook(.invalidate);
        return s;
    }

    pub fn deinit(self: *State) void {
        self.win.deinit();
        const alloc = self.render.allocator;
        self.title_data.minimized.deinit(alloc);
        alloc.destroy(self);
    }

    pub fn drawFailLogDue(s: *State, id: ?usize, now: i64) bool {
        const slot = if (id) |i| @min(i, s.draw_fail_log_ms.len - 1) else s.draw_fail_log_ms.len - 1;
        return failLogDue(&s.draw_fail_log_ms[slot], now, draw_fail_log_interval_ms);
    }
};
