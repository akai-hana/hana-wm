//! Bar subsystem contract: X-free shared vocabulary and the `Segment` hook set.
//! X-owned values cross as named opaque pointers (`DrawCtx`, `Connection`,
//! `BarState`) whose concrete shapes live in the engine/modules.

const std = @import("std");
const types = @import("types");
const bar_config = @import("bar.config");

pub const DrawCtx = opaque {};
pub const Connection = opaque {};
pub const BarState = opaque {};

/// Services the bar passes to mechanism segments (the prompt) at init.
pub const BarHandlers = struct {
    presentForPrompt: *const fn () void,
    dismissAfterPrompt: *const fn () void,
    isBarWindow: *const fn (u32) bool,
};

/// X-free key-press facts projected by the bar at the event boundary.
pub const KeyPress = struct {
    response_type: u8,
    state: u16,
    detail: u8,
    /// Layout/lock-aware keysym from the core XKB state.
    keysym: u32,
};

/// Core fact revisions that cause a segment repaint.
pub const DirtySources = packed struct(u2) {
    focus: bool = false,
    frame: bool = false,
};

/// Runtime overlay provider bound by a segment that owns a slot.
pub const BarOverlay = struct {
    is_active: *const fn () bool,
    toggle: *const fn () void,
    draw: *const fn (*DrawCtx, x: u16) anyerror!u16,
    /// True while the overlay has visual state needing repaint; cleared by draw.
    needsRepaint: *const fn () bool,
};

/// X-free per-frame environment for a segment's draw.
pub const DrawEnv = struct {
    config: *const bar_config.Config,
    height: u16,
    allocator: std.mem.Allocator,
    width: u16 = 0,
    name: []const u8 = "",
    frame: Frame,
};

/// What a segment painted. Zero width is a valid success, not an error.
pub const Painted = struct {
    end_x: u16,
    width: u16 = 0,

    pub inline fn span(start_x: u16, end_x: u16) Painted {
        return .{ .end_x = end_x, .width = end_x -| start_x };
    }

    pub inline fn nothing(start_x: u16) Painted {
        return .{ .end_x = start_x, .width = 0 };
    }
};

/// Live workspace facts readable by every segment hook.
pub const Frame = struct {
    workspace_count: u32 = 0,
    current_workspace: u8 = 0,
    is_all_view_active: bool = false,
    workspace_has_windows: []const bool = &.{},
};

/// Named click facts so direction/offset fields cannot be transposed.
pub const ClickCtx = struct {
    offset: u16,
    is_left: bool,
    is_right: bool,
    state: *BarState,
    title_click: *const fn (*BarState, u16) void,
    redraw: *const fn () void,
};

fn collectCount(comptime entries: anytype) usize {
    const info = @typeInfo(@TypeOf(entries)).@"struct";
    comptime var count: usize = 0;
    for (info.field_names) |name| {
        const v = @field(entries, name);
        count += if (@TypeOf(v) == Segment) 1 else v.len;
    }
    return count;
}

/// Flattens a tuple of single segments and segment slices in order.
pub fn collect(comptime entries: anytype) [collectCount(entries)]Segment {
    const info = @typeInfo(@TypeOf(entries)).@"struct";
    return comptime blk: {
        var out: [collectCount(entries)]Segment = undefined;
        var n: usize = 0;
        for (info.field_names) |name| {
            const v = @field(entries, name);
            if (@TypeOf(v) == Segment) {
                out[n] = v;
                n += 1;
            } else {
                for (v) |s| {
                    out[n] = s;
                    n += 1;
                }
            }
        }
        break :blk out;
    };
}

/// Hook set for every bar segment module. Generated `bar_modules` iterates it
/// uniformly; unbound hooks stay null.
pub const Segment = struct {
    /// Config identity, unique across the registry.
    name: []const u8 = "",
    /// Self-refreshing segment ticked on each second boundary and repainted in
    /// its own slot; no self-ticking segment skips the timer path.
    self_ticking: bool = false,
    /// Claims a share of the reserved center slot, split evenly in layout order.
    center_slot: bool = false,
    dirty_sources: DirtySources = .{},
    /// True while the segment has continuous visual state needing repaint.
    needsRepaint: ?*const fn () bool = null,
    clickable: bool = true,
    init: ?*const fn (std.mem.Allocator, *const Connection, ?*const BarHandlers) anyerror!void = null,
    deinit: ?*const fn (std.mem.Allocator) void = null,
    pollTimeoutMs: ?*const fn () i32 = null,
    onPollWakeup: ?*const fn () void = null,
    secondsElapsed: ?*const fn ([]const u8) bool = null,
    invalidate: ?*const fn () void = null,
    /// At most one segment supplies the row's measured clock width.
    measureString: ?*const fn () []const u8 = null,
    naturalWidth: ?*const fn (*const Frame, u16) u16 = null,
    draw: ?*const fn (*DrawCtx, u16) anyerror!Painted = null,
    /// Reports the width actually painted so the row reservation can follow.
    onPainted: ?*const fn (u16) void = null,
    onClick: ?*const fn (*const ClickCtx) bool = null,
    onScroll: ?*const fn (i8, *const fn () void) bool = null,
    onDragMotion: ?*const fn (u16, *const fn () void) bool = null,
    onDragEnd: ?*const fn (*const fn () void) void = null,
    handleKeypress: ?*const fn (*const KeyPress, ?*const types.Action) bool = null,
    /// Returning true drains the request and marks the bar dirty once.
    consumeRedrawRequest: ?*const fn () bool = null,
    invalidateReloadCaches: ?*const fn () void = null,
    onBarShown: ?*const fn () void = null,
    /// At most one segment binds an overlay over another segment's slot.
    overlay: ?BarOverlay = null,
};
