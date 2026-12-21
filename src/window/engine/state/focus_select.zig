//! Pure focus selection and model-side focus writers (no X, no pipeline).

const std = @import("std");
const model_mod = @import("model");
const types = @import("types");

pub fn setFocus(m: *model_mod.Model, win: model_mod.WindowId) void {
    if (!m.store.has(win)) return;
    m.focused = win;
    const list = &m.ws[m.current.index].focus_mru;
    _ = list.removeValue(win);
    _ = list.pushFrontEvictingTail(win);
}

pub fn clearFocus(m: *model_mod.Model) void {
    m.focused = null;
}

pub inline fn focusedBorderColor(m: *const model_mod.Model, win: model_mod.WindowId, focused_px: u32, unfocused_px: u32) u32 {
    return if (m.focused == win) focused_px else unfocused_px;
}

fn qualifies(m: *const model_mod.Model, cand: model_mod.WindowId, ws: model_mod.WSId, excluded: ?model_mod.WindowId) bool {
    return cand != excluded and model_mod.visibleOn(m, cand, ws);
}

pub fn previousFocusCandidate(m: *const model_mod.Model, ws: model_mod.WSId, focused: model_mod.WindowId) ?model_mod.WindowId {
    for (m.ws[ws.index].focus_mru.constSlice()) |cand| if (cand != focused and model_mod.visibleOn(m, cand, ws)) return cand;
    return null;
}

/// Fallback order: focus MRU newest-first, reversed tiled order, floating.
pub fn fallbackFocusCandidate(m: *const model_mod.Model, ws: model_mod.WSId, excluded: ?model_mod.WindowId) ?model_mod.WindowId {
    const ws_state = &m.ws[ws.index];
    for (ws_state.focus_mru.constSlice()) |cand| if (qualifies(m, cand, ws, excluded)) return cand;
    var tiled_buf: [model_mod.store_capacity]model_mod.WindowId = undefined;
    var j = model_mod.tiledOrderOnWs(m, ws, &tiled_buf);
    while (j > 0) {
        j -= 1;
        if (qualifies(m, tiled_buf[j], ws, excluded)) return tiled_buf[j];
    }
    var it = m.store.iterator();
    while (it.next()) |row| {
        if (row.val.anchor != .floating or row.val.presence == .covering) continue;
        if (row.key == excluded or !model_mod.visibleEntry(m, row.val, ws)) continue;
        if (ws_state.tiled_order.indexOfScalar(row.key) == null) return row.key;
    }
    return null;
}

/// Visible windows of `ws` in on-screen order for cycling.
pub fn collectCyclePool(m: *const model_mod.Model, ws: model_mod.WSId, buf: []model_mod.WindowId) usize {
    if (model_mod.coveringOccupantOn(m, ws, .anchored_or_visible)) |occ| {
        if (buf.len == 0) return 0;
        buf[0] = occ;
        return 1;
    }
    var seen: [model_mod.store_capacity]bool = @splat(false);
    var n = model_mod.tiledOrderOnWs(m, ws, buf);
    var kept: usize = 0;
    for (buf[0..n]) |w| {
        const slot = m.store.indexOf(w) orelse continue;
        if (!model_mod.visibleEntry(m, m.store.at(slot).val, ws)) continue;
        seen[slot] = true;
        buf[kept] = w;
        kept += 1;
    }
    n = kept;
    for (0..m.store.count()) |slot| {
        if (n == buf.len) break;
        if (seen[slot]) continue;
        const row = m.store.at(slot);
        if (!model_mod.visibleEntry(m, row.val, ws)) continue;
        buf[n] = row.key;
        n += 1;
    }
    return n;
}

pub fn cycleTarget(m: *const model_mod.Model, focused: ?model_mod.WindowId, dir: types.Dir) ?model_mod.WindowId {
    const forward = dir == .forward;
    var buf: [model_mod.store_capacity]model_mod.WindowId = undefined;
    const len = collectCyclePool(m, m.current, &buf);
    if (len == 0) return null;
    const wins = buf[0..len];
    if (len == 1) return if (focused == wins[0]) null else wins[0];
    const sentinel: usize = if (forward) len - 1 else 0;
    const idx = if (focused) |w| std.mem.indexOfScalar(model_mod.WindowId, wins, w) orelse sentinel else sentinel;
    return wins[model_mod.wrapIndex(idx, if (forward) 1 else -1, len)];
}
