//! X-gated integration test for hover-switching workspace tags: holding the
//! left button on the workspaces segment and moving across tag cells switches
//! workspaces without another press. A real workspace switch takes a pipeline
//! server grab, so this runs over the shared X fixture and skips headless.

// x-gated: true

// build-gate: bar, workspaces

const std = @import("std");
const testing = std.testing;

const core = @import("core");
const xcb = core.xcb;
const pipeline = @import("pipeline");
const query = @import("query");
const drawing = @import("drawing");
const bar_config = @import("bar.config");
const fixture = @import("fixture");
const state = @import("state");
const render = @import("render");
const segmod = @import("segment");
const input_events = @import("input_events");
const masks = @import("masks");

const bar_w: u16 = 480;
const bar_h: u16 = 24;

fn setWorkspacesLayout(cfg: *@import("composed").Config) !void {
    const alloc = std.heap.page_allocator;
    bar_config.freeBarLayouts(&cfg.bar.layout, alloc, true);
    var lay = bar_config.BarLayout{ .position = .left, .segments = .empty };
    errdefer lay.deinit(alloc);
    const name = try alloc.dupe(u8, "workspaces");
    errdefer alloc.free(name);
    try lay.segments.append(alloc, name);
    try cfg.bar.layout.append(alloc, lay);
}

fn cellX(bound: state.SegBound, cell_w: u16, idx: u16) i16 {
    return @intCast(bound.x + idx * cell_w + cell_w / 2);
}

test "left-drag across workspace tags switches as motion enters each cell" {
    const fx = try fixture.setUp("workspaces drag");
    defer fx.deinit();

    const cs = core.getState();
    try setWorkspacesLayout(cs.config);

    const alloc = testing.allocator;
    const dc = try drawing.DrawContext.initImage(alloc, bar_w, bar_h, 96.0);
    defer dc.deinit();
    const s = try state.State.init(alloc, fx.conn, 0, 0, bar_w, bar_h, dc, cs.config.bar);
    defer {
        state.gBar.state = null;
        s.title_data.minimized.deinit(alloc);
        alloc.destroy(s);
    }
    state.gBar.state = s;

    render.markDirty(s);
    render.performDraw();

    const id = segmod.segId("workspaces").?;
    const b = render.recordedBound(s, id).?;
    const m = pipeline.mut();
    const count = query.getWorkspaceCount();
    try testing.expect(count >= 7);
    // The first layout reserves fallback_width before the module has measured,
    // so derive the cell size from the config rather than dividing the bound.
    const cell_w: u16 = cs.config.bar.scaledWorkspaceWidth(bar_h);
    try testing.expect(cell_w > 0);

    var press: xcb.xcb_button_press_event_t = std.mem.zeroes(xcb.xcb_button_press_event_t);
    press.event_x = cellX(b, cell_w, 1);
    press.detail = masks.mouse_button_left;
    input_events.handleButtonPress(&press);
    try testing.expectEqual(@as(usize, 1), m.current.index);
    try testing.expectEqual(id, s.drag_segment.?);

    var motion: xcb.xcb_motion_notify_event_t = std.mem.zeroes(xcb.xcb_motion_notify_event_t);
    motion.event_x = cellX(b, cell_w, 3);
    input_events.handleButtonMotion(&motion);
    try testing.expectEqual(@as(usize, 3), m.current.index);

    // Crossing into a later cell switches again without a fresh press.
    motion.event_x = cellX(b, cell_w, 6);
    input_events.handleButtonMotion(&motion);
    try testing.expectEqual(@as(usize, 6), m.current.index);

    // Release ends the hover: further motion must not switch.
    var rel: xcb.xcb_button_release_event_t = std.mem.zeroes(xcb.xcb_button_release_event_t);
    rel.detail = masks.mouse_button_left;
    input_events.handleButtonRelease(&rel);
    try testing.expect(s.drag_segment == null);
    motion.event_x = cellX(b, cell_w, 2);
    input_events.handleButtonMotion(&motion);
    try testing.expectEqual(@as(usize, 6), m.current.index);
}
