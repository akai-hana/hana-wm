//! Shared bar-surface contract: the hook table core calls into whether the
//! optional bar is present (real implementation) or absent (no-op adapter).

const xcb = @import("xcb").xcb;
const types = @import("types");
const model = @import("model");

pub const Surfaces = struct {
    init: *const fn () anyerror!void,
    deinit: *const fn () void,
    // Event-loop hooks.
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
    barForcedHiddenByFullscreen: ?*const fn (*const model.Model, u8) bool,
    chromeToggleOverlay: *const fn () void,
};
