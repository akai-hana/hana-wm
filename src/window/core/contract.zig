//! Window subsystem hook set (`WindowModule`): modules bind only the hooks
//! they own. Pure vocabulary, no X11, no feature imports. Single-binder hooks
//! are grouped into family structs; lifecycle/persistence/protocol hooks stay
//! flat multi-binder.

const std = @import("std");
const model = @import("model");
const dispatch = @import("contract_dispatch");

/// Hide/restore hooks (minimize module); `.parked` presence is the state.
pub const HideHooks = struct {
    hideWindow: ?*const fn (*model.Model, model.WindowId) anyerror!void = null,
    restoreWindow: ?*const fn (*model.Model, model.WindowId) void = null,
    restoreCandidateOn: ?*const fn (*const model.Model, model.WSId, model.RestoreOrder) ?model.WindowId = null,
    restoreOnWs: ?*const fn (*model.Model, model.WSId) void = null,
    latestHiddenOnWs: ?*const fn (*const model.Model, model.WSId) ?model.WindowId = null,
    isWindowHidden: ?*const fn (*const model.Model, model.WindowId) bool = null,
    collectHiddenSet: ?*const fn (
        *const model.Model,
        *std.AutoHashMapUnmanaged(model.WindowId, void),
        std.mem.Allocator,
    ) void = null,
};

/// Screen-covering state hooks (fullscreen module). Reads stay model queries.
pub const CoveringHooks = struct {
    toggleCovering: ?*const fn (*model.Model, model.WindowId) bool = null,
    /// One-way release; never enters covering mode.
    releaseCovering: ?*const fn (*model.Model, model.WindowId) void = null,
    moveCoveringTo: ?*const fn (*model.Model, model.WindowId, model.WSId) void = null,
};

/// Workspace tag/mask mutation hooks (workspaces module).
pub const WorkspacesHooks = struct {
    sendToWs: ?*const fn (*model.Model, model.WindowId, model.WSId) void = null,
    addToWs: ?*const fn (*model.Model, model.WindowId, model.WSId, bool) void = null,
    removeFromWs: ?*const fn (*model.Model, model.WindowId, model.WSId) bool = null,
    togglePin: ?*const fn (*model.Model, model.WindowId) void = null,
    toggleAllView: ?*const fn (*model.Model) bool = null,
};

/// Floating window geometry hooks (floating module).
pub const FloatingHooks = struct {
    setFloatingRect: ?*const fn (*model.Model, model.WindowId, model.Rect) void = null,
    honorConfigureRequest: ?*const fn (
        *model.Model,
        model.WindowId,
        model.ConfigureReq,
    ) model.HonorDecision = null,
};

/// Pointer-driven drag/resize state machine hooks (floating module).
pub const DragHooks = struct {
    startDrag: ?*const fn (u32, u8, i16, i16) void = null,
    stopDrag: ?*const fn () void = null,
    /// Shift-held allows resizing outside the window's PAspect band.
    updateDrag: ?*const fn (i16, i16, bool) void = null,
    isDragging: ?*const fn () bool = null,
    isResizingWindow: ?*const fn (u32) bool = null,
    cancelDragForWindow: ?*const fn (u32) void = null,
};

/// User-facing commands. Each resolves the live model through the pipeline.
pub const CommandHooks = struct {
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
};

/// Border color policy hooks (optional borders module). Absent module leaves
/// configured width intact with pixel 0.
pub const BordersHooks = struct {
    colorOf: ?*const fn (model.WindowId, *const model.Model) u32 = null,
    updateWorkspaceBorders: ?*const fn () void = null,
    updateFloatingWindowBorders: ?*const fn () void = null,
    reloadBorders: ?*const fn () void = null,
};

/// (family field name, family struct) pairs; `hookFamily` keys off this.
const families = .{
    .{ "hide", HideHooks },
    .{ "covering", CoveringHooks },
    .{ "workspaces", WorkspacesHooks },
    .{ "floating", FloatingHooks },
    .{ "drag", DragHooks },
    .{ "command", CommandHooks },
    .{ "borders", BordersHooks },
};

/// Every module under `src/window/modules/` binds its `pub const module` to
/// this type. Dispatch order matches the generated registry scan order.
pub const WindowModule = struct {
    /// Stable identity stamped onto persisted window blobs; required and
    /// unique for any module binding `serializeWindow`.
    name: []const u8 = "",

    init: ?*const fn () anyerror!void = null,
    deinit: ?*const fn () void = null,
    notifyConfigureIfPending: ?*const fn (u32, u16, u16) void = null,
    onWindowGone: ?*const fn (u32) void = null,
    /// Persistence hooks; `deserializeWindow` returns whether the module
    /// claimed the blob. The claiming module's name is stamped on save so
    /// adoption can fast-path by name and fall back to magic-byte scan.
    serializeWindow: ?*const fn (*const model.Model, u32, std.mem.Allocator) ?[]const u8 = null,
    deserializeWindow: ?*const fn (u32, []const u8, *model.Model) bool = null,
    setEwmhFullscreenState: ?*const fn (u32, bool) void = null,
    armPendingBarHide: ?*const fn (u32) void = null,
    armPendingBarShow: ?*const fn (u32) void = null,
    resolvePendingBarNow: ?*const fn (u32) void = null,

    hide: HideHooks = .{},
    covering: CoveringHooks = .{},
    workspaces: WorkspacesHooks = .{},
    floating: FloatingHooks = .{},
    drag: DragHooks = .{},
    command: CommandHooks = .{},
    borders: BordersHooks = .{},

    /// Single-binder hook names derived from the family structs. Generated
    /// registries assert at most one binder per name.
    pub const single_binder_hooks = blk: {
        @setEvalBranchQuota(20_000);
        var count: usize = 0;
        for (families) |fam| count += @typeInfo(fam[1]).@"struct".field_names.len;
        var out: [count][]const u8 = undefined;
        var i: usize = 0;
        for (families) |fam| {
            for (@typeInfo(fam[1]).@"struct".field_names) |name| {
                out[i] = name;
                i += 1;
            }
        }
        break :blk out;
    };

    /// Flat hooks dispatched by explicit registry loops; together with
    /// `single_binder_hooks` this partitions all top-level hook fields.
    pub const multi_binder_hooks = [_][]const u8{
        "init",                     "deinit",
        "notifyConfigureIfPending", "onWindowGone",
        "serializeWindow",          "deserializeWindow",
        "setEwmhFullscreenState",   "armPendingBarHide",
        "armPendingBarShow",        "resolvePendingBarNow",
    };

    /// Non-hook top-level fields: identity plus family containers.
    pub const non_hook_fields = [_][]const u8{
        "name",     "hide", "covering", "workspaces",
        "floating", "drag", "command",  "borders",
    };

    pub fn hookFamily(comptime hook: []const u8) ?usize {
        @setEvalBranchQuota(20_000);
        for (families, 0..) |fam, i| {
            for (@typeInfo(fam[1]).@"struct".field_names) |name| {
                if (std.mem.eql(u8, name, hook)) return i;
            }
        }
        return null;
    }

    pub fn hookBinds(m: WindowModule, comptime hook: []const u8) bool {
        const fi = hookFamily(hook) orelse @compileError(
            "WindowModule has no hook '" ++ hook ++ "' in any family; " ++
                "single_binder_hooks is derived from the family structs, " ++
                "so this name cannot be dispatched",
        );
        inline for (families, 0..) |fam, i| {
            if (i == fi) return @field(@field(m, fam[0]), hook) != null;
        }
        unreachable;
    }
};

comptime {
    @setEvalBranchQuota(20_000);
    for (@typeInfo(WindowModule).@"struct".field_names) |name| {
        if (dispatch.isListed(&WindowModule.non_hook_fields, name)) continue;
        const s = dispatch.isListed(&WindowModule.single_binder_hooks, name);
        const m = dispatch.isListed(&WindowModule.multi_binder_hooks, name);
        if (s == m) @compileError(
            "WindowModule hook '" ++ name ++ "' must be listed in EXACTLY one of " ++
                "single_binder_hooks / multi_binder_hooks (single=" ++
                (if (s) "yes" else "no") ++ ", multi=" ++ (if (m) "yes" else "no") ++
                "); it is the dispatch cardinality, not a detail",
        );
    }
    dispatch.assertListedFields(WindowModule, "multi_binder_hooks", &WindowModule.multi_binder_hooks);
    dispatch.assertListedFields(WindowModule, "non_hook_fields", &WindowModule.non_hook_fields);
    for (WindowModule.single_binder_hooks, 0..) |hook, i| {
        if (WindowModule.hookFamily(hook) == null) @compileError(
            "single_binder_hooks contains '" ++ hook ++ "', which no family struct declares",
        );
        for (WindowModule.single_binder_hooks[i + 1 ..]) |later| {
            if (std.mem.eql(u8, hook, later)) @compileError(
                "single_binder_hooks lists '" ++ hook ++ "' twice (two families claim one hook name)",
            );
        }
    }
}
