//! Window-state admission mutations over the model.

const std = @import("std");
const model = @import("model");

pub fn register(m: *model.Model, win: model.WindowId, hint_ws: ?model.WSId) error{CapacityFull}!void {
    if (m.store.has(win)) return;
    const target: model.WSId = hint_ws orelse m.current;
    std.debug.assert(target.isValid());
    _ = try m.store.put(win, .{ .mask = model.bit(target), .anchor = .tiled });
    if (!m.ws[target.index].tiled_order.append(win)) {
        _ = m.store.remove(win);
        return error.CapacityFull;
    }
}

pub fn unregister(m: *model.Model, win: model.WindowId) void {
    if (!m.store.remove(win)) return;
    for (&m.ws) |*s| {
        model.removeValue(&s.tiled_order, win);
        model.removeValue(&s.focus_mru, win);
    }
    if (m.focused == win) m.focused = null;
}

/// Applies a pre-reconcile delta to the shown view's params (all-view copy when
/// active, else current workspace).
pub fn applyViewParamsDelta(m: *model.Model, delta: model.LayoutParams) void {
    m.viewParams().* = delta;
}
