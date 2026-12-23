//! No-op UI surfaces used when the optional bar subsystem is absent.

const xcb = @import("xcb").xcb;
const types = @import("types");
const surfaces_port = @import("surfaces_port");

pub const Surfaces = surfaces_port.Surfaces;

fn noop() void {}
fn init() anyerror!void {}
fn pollTimeoutMs() ?i32 {
    return null;
}
fn handleExpose(_: *const xcb.xcb_expose_event_t) void {}
fn chromeHandleKeypress(_: *const xcb.xcb_key_press_event_t, _: u32, _: ?*const types.Action) bool {
    return false;
}
fn isBarWindow(_: u32) bool {
    return false;
}
fn handleButtonPress(_: *const xcb.xcb_button_press_event_t) void {}
fn handleButtonMotion(_: *const xcb.xcb_motion_notify_event_t) void {}
fn handleButtonRelease(_: *const xcb.xcb_button_release_event_t) void {}
fn setBarState(_: types.Action) void {}
fn updateBarVisibilityForWorkspace(_: u8) void {}

pub const surfaces = Surfaces{
    .init = init,
    .deinit = noop,
    .handleExpose = handleExpose,
    .updateIfDirty = noop,
    .pollTimeoutMs = pollTimeoutMs,
    .onPollWakeup = noop,
    .updateClock = noop,
    .onReload = noop,
    .chromeHandleKeypress = chromeHandleKeypress,
    .isBarWindow = isBarWindow,
    .handleButtonPress = handleButtonPress,
    .handleButtonMotion = handleButtonMotion,
    .handleButtonRelease = handleButtonRelease,
    .setBarState = setBarState,
    .updateBarVisibilityForWorkspace = updateBarVisibilityForWorkspace,
    .hideBarForFullscreen = noop,
    .toggleBarSegmentAnchor = noop,
    .barForcedHiddenByFullscreen = null,
    .chromeToggleOverlay = noop,
};
