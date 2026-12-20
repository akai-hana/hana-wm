//! No-op UI surfaces used when the optional bar subsystem is absent.

const xcb = @import("xcb").xcb;
const types = @import("types");

pub const Surfaces = struct {
    init: *const fn () anyerror!void,
    deinit: *const fn () void,
    handleExpose: *const fn (*const xcb.xcb_expose_event_t) void,
    updateIfDirty: *const fn () void,
    pollTimeoutMs: *const fn () ?i32,
    onPollWakeup: *const fn () void,
    updateClock: *const fn () void,
    onReload: *const fn () void,
    chromeHandleKeypress: *const fn (*const xcb.xcb_key_press_event_t, u32, ?*const types.Action) bool,
    isBarWindow: *const fn (u32) bool,
    handleButtonPress: *const fn (*const xcb.xcb_button_press_event_t) void,
    handleButtonMotion: *const fn (*const xcb.xcb_motion_notify_event_t) void,
    handleButtonRelease: *const fn (*const xcb.xcb_button_release_event_t) void,
    setBarState: *const fn (types.Action) void,
    updateBarVisibilityForWorkspace: *const fn (u8) void,
    hideBarForFullscreen: *const fn () void,
    toggleBarSegmentAnchor: *const fn () void,
    barForcedHiddenByFullscreen: ?*const fn (*const @import("model").Model, u8) bool,
    chromeToggleOverlay: *const fn () void,
};

fn noop() void {}
fn init() anyerror!void {}
fn pollTimeoutMs() ?i32 {
    return null;
}
fn isFalse() bool {
    return false;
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
