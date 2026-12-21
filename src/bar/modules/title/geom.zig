//! Title-segment geometry shared by split-view draw and click hit-test.
//! `segmentBounds` and its inverse must agree or clicks select neighbours.

const std = @import("std");

const segmod = @import("segment");
const vocab = @import("vocab");

const max_visible_windows = segmod.max_visible_windows;
const TitleSnapshot = vocab.TitleSnapshot;

const WindowInfo = struct {
    window: u32,
    x: i16,
    y: i16,
    title: []const u8,
    minimized: bool,
};

/// Minimized last, non-negative x before negative x, LTR-by-x then TTB-by-y,
/// tie-break by window ID. Focus is not a sort key so tiles do not jump.
fn compareWindows(_: void, a: WindowInfo, b: WindowInfo) bool {
    if (a.minimized != b.minimized) return !a.minimized;
    if ((a.x < 0) != (b.x < 0)) return a.x >= 0;
    if (a.x != b.x) return a.x < b.x;
    if (a.y != b.y) return a.y < b.y;
    return a.window < b.window;
}

/// Caller-frame scratch for the gather phase, shared by hitTest and draw.
pub const GatherScratch = struct {
    window_infos: [max_visible_windows]WindowInfo = undefined,

    pub fn gather(
        self: *GatherScratch,
        snapshot: TitleSnapshot,
    ) ?[]WindowInfo {
        var info_count: usize = 0;
        for (snapshot.entries[0..@min(snapshot.entries.len, max_visible_windows)]) |entry| {
            const wgeom = entry.geom;
            self.window_infos[info_count] = .{
                .window = entry.window,
                .x = wgeom.x,
                .y = wgeom.y,
                .title = entry.title,
                .minimized = snapshot.minimized_set.contains(entry.window),
            };
            info_count += 1;
        }
        if (info_count == 0) return null;
        const window_infos = self.window_infos[0..info_count];
        std.sort.heap(WindowInfo, window_infos, {}, compareWindows);
        return window_infos;
    }
};

pub const ClickTarget = struct {
    window: u32,
    minimized: bool,
};

/// Segment `i` of `count` spans [i*W/count, (i+1)*W/count).
pub fn segmentBounds(total_width: u16, i: usize, count: u32) struct { x: u16, w: u16 } {
    const x0: u16 = @intCast(@divFloor(@as(u32, @intCast(i)) * total_width, count));
    const x1: u16 = @intCast(@divFloor(@as(u32, @intCast(i + 1)) * total_width, count));
    return .{ .x = x0, .w = x1 - x0 };
}

/// Inverse of segmentBounds: the unique `i` whose [x, x+w) covers `offset_x`.
/// A floor-based formula would mis-map tile-boundary pixels to the left.
pub fn segmentIndexOfX(total_width: u16, offset_x: u16, count: u32) usize {
    // ceil((offset_x + 1) * count / total_width) - 1, in integer math.
    const num = (@as(u32, offset_x) + 1) * count + total_width - 1;
    return @intCast(@min(count - 1, @divFloor(num, total_width) - 1));
}

pub fn hitTest(snapshot: TitleSnapshot, width: u16, offset_x: u16) ?ClickTarget {
    const entries = snapshot.entries;
    if (entries.len == 0) return null;

    const win = if (entries.len == 1) entries[0].window else blk: {
        if (width == 0) return null;
        var scratch: GatherScratch = .{};
        const sorted = scratch.gather(snapshot) orelse return null;
        break :blk sorted[segmentIndexOfX(width, offset_x, @intCast(sorted.len))].window;
    };
    return .{ .window = win, .minimized = snapshot.minimized_set.contains(win) };
}
