//! XCB C header translation and protocol aliases/casts shared across x11 modules.

pub const xcb = @import("c_xcb");

pub const Connection = *xcb.xcb_connection_t;
pub const Screen = *xcb.xcb_screen_t;

pub inline fn eventCast(comptime T: type, event: *anyopaque) T {
    return @ptrCast(@alignCast(event));
}
