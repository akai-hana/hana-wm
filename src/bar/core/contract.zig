//! Bar subsystem contract: X-free shared vocabulary and the `Segment` hook set.

const std = @import("std");
const types = @import("types");
const bar_config = @import("bar.config");

pub const DrawCtx = opaque {};
pub const Connection = opaque {};
pub const BarState = opaque {};

pub const BarHandlers = struct {
    presentForPrompt: *const fn () void,
    dismissAfterPrompt: *const fn () void,
    isBarWindow: *const fn (u32) bool,
};

pub const KeyPress = struct {
    response_type: u8,
    state: u16,
    detail: u8,
    keysym: u32,
};

pub const DirtySources = packed struct(u2) {
    focus: bool = false,
    frame: bool = false,
};

// Callbacks return anyerror because module hooks are an open extension seam:
// a dropped-in module may fail with its own I/O or allocation errors, and the
// bar reports/logs them at the hook boundary.
pub const BarOverlay = struct {
    is_active: *const fn () bool,
    toggle: *const fn () void,
    draw: *const fn (*DrawCtx, x: u16) anyerror!u16,
    needsRepaint: *const fn () bool,
};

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

pub const Frame = struct {
    workspace_count: u32 = 0,
    current_workspace: u8 = 0,
    is_all_view_active: bool = false,
    workspace_has_windows: []const bool = &.{},
};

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

// Module hooks are an open seam (drop-in modules own their failure modes), so
// init/draw keep anyerror and the engine logs or falls back at the call site.
// `module` in segment.zig wraps this type; new hooks belong here only.
pub const Segment = struct {
    name: []const u8 = "",
    self_ticking: bool = false,
    center_slot: bool = false,
    dirty_sources: DirtySources = .{},
    needsRepaint: ?*const fn () bool = null,
    clickable: bool = true,

    init: ?*const fn (std.mem.Allocator, *const Connection, ?*const BarHandlers) anyerror!void = null,
    deinit: ?*const fn (std.mem.Allocator) void = null,
    pollTimeoutMs: ?*const fn () i32 = null,
    onPollWakeup: ?*const fn () void = null,
    secondsElapsed: ?*const fn ([]const u8) bool = null,
    invalidate: ?*const fn () void = null,

    measureString: ?*const fn () []const u8 = null,
    naturalWidth: ?*const fn (*const Frame, u16) u16 = null,
    draw: ?*const fn (*DrawCtx, u16) anyerror!Painted = null,
    onPainted: ?*const fn (u16) void = null,
    onClick: ?*const fn (*const ClickCtx) bool = null,
    onScroll: ?*const fn (i8, *const fn () void) bool = null,
    onDragMotion: ?*const fn (u16, *const fn () void) bool = null,
    onDragEnd: ?*const fn (*const fn () void) void = null,
    handleKeypress: ?*const fn (*const KeyPress, ?*const types.Action) bool = null,
    consumeRedrawRequest: ?*const fn () bool = null,
    invalidateReloadCaches: ?*const fn () void = null,
    onBarShown: ?*const fn () void = null,
    overlay: ?BarOverlay = null,
};
