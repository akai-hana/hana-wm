//! XCB C header translation and protocol aliases/casts shared across x11
//! modules. The single xcb/xcbext/randr/xkb translation unit (built from
//! src/c/xcb.h) is re-exported here; other x11 modules name protocol through
//! this leaf layer rather than through core.

pub const xcb = @import("c_xcb");

pub const Connection = *xcb.xcb_connection_t;
pub const Screen = *xcb.xcb_screen_t;

/// Narrows a queued `*anyopaque` event to its concrete xcb event type. Lives
/// here, beside the translation unit, because the cast is only meaningful against the
/// protocol's own event structs.
pub inline fn eventCast(comptime T: type, event: *anyopaque) T {
    return @ptrCast(@alignCast(event));
}
