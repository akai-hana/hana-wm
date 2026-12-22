//! Root-window cursor theming plus the startup mouse-bind reachability report.
const std = @import("std");

const core = @import("core");
const xcb = core.xcb;
const log = std.log.scoped(.cursor);
const mouse = @import("mouse");
const build_options = @import("build_options");

const Context = opaque {};

extern fn xcb_cursor_context_new(conn: core.Connection, screen: *xcb.xcb_screen_t, ctx: *?*Context) c_int;
extern fn xcb_cursor_load_cursor(ctx: *Context, name: [*:0]const u8) u32;
extern fn xcb_cursor_context_free(ctx: ?*Context) void;

fn setupRoot(conn: core.Connection, screen: core.Screen) void {
    if (comptime !build_options.has_cursor) return;

    var cursor_ctx: ?*Context = null;
    if (xcb_cursor_context_new(conn, screen, &cursor_ctx) < 0) return;
    defer xcb_cursor_context_free(cursor_ctx);

    const cursor = xcb_cursor_load_cursor(cursor_ctx.?, "left_ptr");
    if (cursor == xcb.XCB_NONE) return;

    const cookie = xcb.xcb_change_window_attributes_checked(conn, screen.root, xcb.XCB_CW_CURSOR, &[_]u32{cursor});
    if (xcb.xcb_request_check(conn, cookie)) |err| {
        std.c.free(err);
        log.err("Failed to set root cursor", .{});
    }

    // The server reference-counts cursors; freeing our handle is safe;
    // it stays alive as long as the root window holds a reference.
    _ = xcb.xcb_free_cursor(conn, cursor);
}

pub fn setup(conn: core.Connection, screen: core.Screen) void {
    setupRoot(conn, screen);
    mouse.reportUndeliverableMouseBinds();
}
