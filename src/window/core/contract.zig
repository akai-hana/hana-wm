//! Window hook contract. Modules bind only hooks they own; absent hooks stay
//! null. Dispatch order is the generated registry's sorted order.

const std = @import("std");
const model = @import("model");

pub const WindowModule = struct {
    name: []const u8 = "",

    init: ?*const fn () anyerror!void = null,
    deinit: ?*const fn () void = null,
    notifyConfigureIfPending: ?*const fn (u32, u16, u16) void = null,
    onWindowGone: ?*const fn (u32) void = null,
    serializeWindow: ?*const fn (*const model.Model, u32, std.mem.Allocator) ?[]const u8 = null,
    deserializeWindow: ?*const fn (u32, []const u8, *model.Model) bool = null,
    setEwmhFullscreenState: ?*const fn (u32, bool) void = null,
    armPendingBarHide: ?*const fn (u32) void = null,
    armPendingBarShow: ?*const fn (u32) void = null,
    resolvePendingBarNow: ?*const fn (u32) void = null,

    hideWindow: ?*const fn (*model.Model, model.WindowId) anyerror!void = null,
    restoreWindow: ?*const fn (*model.Model, model.WindowId) void = null,
    restoreCandidateOn: ?*const fn (*const model.Model, model.WSId, model.RestoreOrder) ?model.WindowId = null,
    restoreOnWs: ?*const fn (*model.Model, model.WSId) void = null,
    latestHiddenOnWs: ?*const fn (*const model.Model, model.WSId) ?model.WindowId = null,
    isWindowHidden: ?*const fn (*const model.Model, model.WindowId) bool = null,
    collectHiddenSet: ?*const fn (*const model.Model, *std.AutoHashMapUnmanaged(model.WindowId, void), std.mem.Allocator) void = null,

    toggleCovering: ?*const fn (*model.Model, model.WindowId) bool = null,
    releaseCovering: ?*const fn (*model.Model, model.WindowId) void = null,
    moveCoveringTo: ?*const fn (*model.Model, model.WindowId, model.WSId) void = null,

    sendToWs: ?*const fn (*model.Model, model.WindowId, model.WSId) void = null,
    addToWs: ?*const fn (*model.Model, model.WindowId, model.WSId, bool) void = null,
    removeFromWs: ?*const fn (*model.Model, model.WindowId, model.WSId) bool = null,
    togglePin: ?*const fn (*model.Model, model.WindowId) void = null,
    toggleAllView: ?*const fn (*model.Model) bool = null,

    setFloatingRect: ?*const fn (*model.Model, model.WindowId, model.Rect) void = null,
    honorConfigureRequest: ?*const fn (*model.Model, model.WindowId, model.ConfigureReq) model.HonorDecision = null,

    startDrag: ?*const fn (u32, u8, i16, i16) void = null,
    stopDrag: ?*const fn () void = null,
    /// Shift-held allows resizing outside the window's PAspect band.
    updateDrag: ?*const fn (i16, i16, bool) void = null,
    isDragging: ?*const fn () bool = null,
    isResizingWindow: ?*const fn (u32) bool = null,
    cancelDragForWindow: ?*const fn (u32) void = null,

    switchWorkspace: ?*const fn (u8) void = null,
    moveToWorkspace: ?*const fn (model.WindowId, u8) void = null,
    /// null pins to all desktops; a value moves to that desktop.
    setDesktop: ?*const fn (model.WindowId, ?u8) void = null,
    toggleTag: ?*const fn (model.WindowId, u8, bool) void = null,
    pinWindow: ?*const fn (model.WindowId) void = null,
    allWorkspaces: ?*const fn () void = null,
    toggleFullscreenWindow: ?*const fn (model.WindowId) void = null,
    /// null flips fullscreen state.
    setFullscreenWindow: ?*const fn (model.WindowId, ?bool) void = null,
    minimizeWindow: ?*const fn (?model.WindowId) void = null,
    unminimize: ?*const fn (model.WindowId) void = null,
    unminimizeOrdered: ?*const fn (model.RestoreOrder) void = null,
    unminimizeAll: ?*const fn () void = null,
    toggleFloatingWindow: ?*const fn (model.WindowId) void = null,

    colorOf: ?*const fn (model.WindowId, *const model.Model) u32 = null,
    updateWorkspaceBorders: ?*const fn () void = null,
    updateFloatingWindowBorders: ?*const fn () void = null,
    reloadBorders: ?*const fn () void = null,
};
