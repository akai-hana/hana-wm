//! Title-segment vocabulary shared by title draw, geom hit-test, and bar.

const std = @import("std");
const drawing = @import("drawing");
const bar_config = @import("bar.config");
const model = @import("model");

pub const TitleRenderContext = struct {
    dc: *drawing.DrawContext,
    config: *const bar_config.Config,
    height: u16,
    start_x: u16,
    width: u16,
};

pub const TitleEntry = struct {
    window: u32,
    /// Borrowed from the WM-owned title cache.
    title: []const u8,
    geom: model.Rect,
};

pub const TitleSnapshot = struct {
    focused_window: ?u32,
    /// The current workspace's windows in frame order.
    entries: []const TitleEntry,
    minimized_set: *const std.AutoHashMapUnmanaged(u32, void),
};
