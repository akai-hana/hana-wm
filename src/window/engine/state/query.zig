//! Read-only accessors over the model singleton.

const std = @import("std");
const core = @import("core");
const pipeline = @import("pipeline");
const model_mod = @import("model");
const usable_area = @import("usable_area");
const build_options = @import("build_options");

fn m() ?*const model_mod.Model {
    if (!core.isModelReady()) return null;
    return pipeline.state();
}

fn entryOf(win: u32) ?model_mod.Entry {
    const mm = m() orelse return null;
    return mm.store.get(win);
}

pub const Entry = struct {
    win: model_mod.WindowId,
    mask: model_mod.Mask,
    presence: model_mod.Presence = .present,
};

/// Double-manage guard; every admission path asks this, never raw store.has.
pub fn isManaged(win: u32) bool {
    const mm = m() orelse return false;
    return mm.store.has(win);
}

/// Null window, root, or one of this layer's own surfaces.
pub inline fn isInvalidWindow(win: u32) bool {
    return win == 0 or win == core.getState().root or usable_area.isSurfaceWindow(win);
}

pub inline fn isValidManagedWindow(win: u32) bool {
    return !isInvalidWindow(win) and isManaged(win);
}

/// Snapshot of the registry into caller's buffer; buffer must hold all entries.
pub fn allWindowsInto(buf: []Entry) []const Entry {
    const mm = m() orelse return &.{};
    const n = mm.store.count();
    std.debug.assert(buf.len >= n);
    var i: usize = 0;
    var it = mm.store.iterator();
    while (it.next()) |row| : (i += 1) buf[i] = .{ .win = row.key, .mask = row.val.mask, .presence = row.val.presence };
    return buf[0..n];
}

pub inline fn getCurrentWorkspace() ?u8 {
    if (!core.isModelReady()) return null;
    return pipeline.state().current.index;
}

/// Derived from live config; collapses to 1 when workspaces are absent or uninit.
pub inline fn getWorkspaceCount() usize {
    if (comptime !build_options.has_workspaces) return 1;
    if (!core.isReady()) return 1;
    return @min(@as(usize, core.getState().config.workspaces.count), model_mod.max_workspaces);
}

pub inline fn isAllViewActive() bool {
    const mm = m() orelse return false;
    return mm.all_view_active;
}

pub fn isTiledMode(win: u32) bool {
    const e = entryOf(win) orelse return false;
    return e.anchor == .tiled;
}

/// Reconciler owns stacking of tiled or covering windows; focus raises must not
/// compete with the winner/float-re-assert pass.
pub fn stackingOwnedByReconcile(win: u32) bool {
    const e = entryOf(win) orelse return false;
    return e.anchor == .tiled or e.presence == .covering;
}

pub inline fn isOnCurrentWorkspace(win: u32) bool {
    const e = entryOf(win) orelse return false;
    return model_mod.maskedOn(e.mask, m().?.current);
}
