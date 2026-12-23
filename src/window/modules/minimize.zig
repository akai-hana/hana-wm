//! Minimize: bounded static record table and model `.parked` presence.

const std = @import("std");
const model = @import("model");
const log = std.log.scoped(.minimize);
const bounded = @import("bounded");
const pipeline = @import("pipeline");
const focus = @import("focus");
const build_options = @import("build_options");
const registry = @import("registry");
const reconcile_tails = @import("reconcile_tails");

const State = struct {
    recs: bounded.BoundedList(Rec, max_minimized) = .{},
    seq: u32 = 0,
};
var minimizeState: State = .{};

fn resetState() void {
    minimizeState = .{};
}

pub fn resetForTests() void {
    resetState();
}

pub fn init() anyerror!void {
    resetState();
}

pub fn deinit() void {
    resetState();
}

pub const max_minimized: usize = 32;

pub const MinimizeError = error{CapacityFull};

const Rec = struct { win: model.WindowId, slot: ?usize, seq: u32, origin: ?model.WSId };

const min_magic: u8 = 0x5A;

const PackedMinimize = extern struct { magic: u8 align(1), slot: u32 align(1), seq: u32 align(1) };

pub fn minimize(m: *model.Model, win: model.WindowId) MinimizeError!void {
    if (isMinimized(m, win)) return;
    if (m.store.get(win) == null) return;
    if (minimizeState.recs.len >= max_minimized) return error.CapacityFull;
    var origin: ?model.WSId = null;
    const slot = parkEntry(m, win, &origin);
    std.debug.assert(minimizeState.recs.append(.{ .win = win, .slot = slot, .seq = minimizeState.seq, .origin = origin }));
    minimizeState.seq = minimizeState.seq +| 1;
}

fn parkEntry(m: *model.Model, win: model.WindowId, origin: *?model.WSId) ?usize {
    origin.* = null;
    const e = m.store.getPtr(win) orelse return null;
    var slot: ?usize = null;
    if (model.findHome(m, win)) |h| {
        slot = m.ws[h.index].tiled_order.indexOfScalar(win);
        model.removeValue(&m.ws[h.index].tiled_order, win);
        origin.* = h;
    }
    e.presence = .parked;
    return slot;
}

pub fn restore(m: *model.Model, win: model.WindowId) void {
    const idx = minimizeState.recs.indexOfByIdField(.win, win) orelse return;
    const rec = minimizeState.recs.slice()[idx];
    const e = m.store.getPtr(win) orelse return;
    if (e.anchor == .tiled) {
        const h: model.WSId = model.preferredSeat(e.*, m.current) orelse return;
        const list = &m.ws[h.index].tiled_order;
        if (!list.append(win)) return;
        if (rec.slot) |s| {
            const same_origin = if (rec.origin) |o| o.eql(h) else false;
            const last = list.len - 1;
            if (same_origin and s < last) {
                list.orderedRemove(last);
                _ = list.insert(s, win);
            }
        }
    }
    e.presence = if (e.covering_ws != null) .covering else .present;
    _ = minimizeState.recs.orderedRemove(idx);
}

fn slotLess(a: ?usize, b: ?usize) bool {
    return a != null and (b == null or a.? < b.?);
}

const RestoreCandidate = struct { win: model.WindowId, slot: ?usize, seq: u32 };

fn parkedOnWs(m: *const model.Model, rec: Rec, ws: model.WSId) bool {
    const e = m.store.get(rec.win) orelse return false;
    return e.presence == .parked and model.taggedOn(e, ws);
}

fn bestSeq(m: *const model.Model, ws: model.WSId, order: model.RestoreOrder, skip_covering: bool) ?model.WindowId {
    var best: ?model.WindowId = null;
    var best_seq: u32 = 0;
    for (minimizeState.recs.constSlice()) |rec| {
        if (!parkedOnWs(m, rec, ws)) continue;
        if (skip_covering) if (m.store.get(rec.win)) |e| if (e.covering_ws != null) continue;
        const better = switch (order) {
            .fifo => best == null or rec.seq < best_seq,
            .lifo => best == null or rec.seq > best_seq,
        };
        if (better) {
            best = rec.win;
            best_seq = rec.seq;
        }
    }
    return best;
}

pub fn restoreCandidate(m: *const model.Model, ws: model.WSId, order: model.RestoreOrder) ?model.WindowId {
    return bestSeq(m, ws, order, false);
}

pub fn latestMinimizedBase(m: *const model.Model, ws: model.WSId) ?model.WindowId {
    return bestSeq(m, ws, .lifo, true);
}

fn restoreLessThan(_: void, a: RestoreCandidate, b: RestoreCandidate) bool {
    if (slotLess(a.slot, b.slot)) return true;
    if (slotLess(b.slot, a.slot)) return false;
    return a.seq < b.seq;
}

pub fn restoreAllOnWs(m: *model.Model, ws: model.WSId) void {
    var cands: [max_minimized]RestoreCandidate = undefined;
    var n: usize = 0;
    for (minimizeState.recs.constSlice()) |rec| {
        if (!parkedOnWs(m, rec, ws)) continue;
        cands[n] = .{ .win = rec.win, .slot = rec.slot, .seq = rec.seq };
        n += 1;
    }
    std.sort.heap(RestoreCandidate, cands[0..n], {}, restoreLessThan);
    for (cands[0..n]) |c| restore(m, c.win);
}

pub fn isMinimized(_: *const model.Model, win: model.WindowId) bool {
    return minimizeState.recs.indexOfByIdField(.win, win) != null;
}

pub fn count() u32 {
    return @intCast(minimizeState.recs.len);
}

pub fn collectHiddenSet(_: *const model.Model, set: *std.AutoHashMapUnmanaged(model.WindowId, void), allocator: std.mem.Allocator) void {
    set.clearRetainingCapacity();
    // Best-effort snapshot for title rendering: on OOM a hidden window is
    // omitted from the set and may show a title/layout hint, but state stays valid.
    for (minimizeState.recs.constSlice()) |rec| set.put(allocator, rec.win, {}) catch {};
}

pub fn serializeWindow(m: *const model.Model, win: u32, alloc: std.mem.Allocator) ?[]const u8 {
    const idx = minimizeState.recs.indexOfByIdField(.win, win) orelse return null;
    const e = m.store.get(win) orelse return null;
    if (e.presence != .parked) return null;
    const rec = minimizeState.recs.slice()[idx];
    const held = alloc.alloc(u8, @sizeOf(PackedMinimize)) catch return null;
    const blob: PackedMinimize = .{ .magic = min_magic, .slot = @intCast(rec.slot orelse std.math.maxInt(u32)), .seq = rec.seq };
    @memcpy(held, std.mem.asBytes(&blob));
    return held;
}

pub fn deserializeWindow(win: u32, bytes: []const u8, m: *model.Model) bool {
    if (bytes.len != 9 or bytes[0] != min_magic) return false;
    if (minimizeState.recs.indexOfByIdField(.win, win) != null) return true;
    if (m.store.getPtr(win) == null) return true;
    if (minimizeState.recs.len >= max_minimized) {
        log.warn("minimize: record list full; window 0x{x} not restored minimized", .{win});
        return true;
    }
    const raw = std.mem.bytesToValue(PackedMinimize, bytes[0..@sizeOf(PackedMinimize)]);
    const slot: ?usize = if (raw.slot == std.math.maxInt(u32)) null else raw.slot;
    var origin: ?model.WSId = null;
    _ = parkEntry(m, win, &origin);
    if (minimizeState.seq <= raw.seq) minimizeState.seq = raw.seq +| 1;
    _ = minimizeState.recs.append(.{ .win = win, .slot = slot, .seq = raw.seq, .origin = origin });
    return true;
}

pub fn onWindowGone(win: u32) void {
    _ = minimizeState.recs.removeById(.win, win);
}

pub fn minimizeWindow(focused: ?model.WindowId) void {
    const win = focused orelse return;
    const m = pipeline.mut();
    const was_focused = m.focused == win;
    const had_cover = reconcile_tails.currentOccupied(m);
    minimize(m, win) catch return;
    reconcile_tails.retileWithFallback(m, had_cover, was_focused);
}

fn armFullscreenBarHideIfNeeded(m: *const model.Model, win: model.WindowId, had_occupant_before: bool) void {
    if (build_options.has_bar and !had_occupant_before and model.coveringOccupantOn(m, m.current, .anchored_or_visible) == win)
        registry.dispatchAll(.armPendingBarHide, .{win});
}

fn restoreTarget(m: *model.Model, win: model.WindowId) void {
    const had_occupant_before = reconcile_tails.currentOccupied(m);
    restore(m, win);
    restoreAndFocus(m, win);
    armFullscreenBarHideIfNeeded(m, win, had_occupant_before);
}

pub fn unminimize(win: model.WindowId) void {
    const m = pipeline.mut();
    if (!isMinimized(m, win)) return;
    restoreTarget(m, win);
}

pub fn unminimizeOrdered(order: model.RestoreOrder) void {
    const m = pipeline.mut();
    const win = restoreCandidate(m, m.current, order) orelse return;
    restoreTarget(m, win);
}

pub fn unminimizeAll() void {
    const m = pipeline.mut();
    const ws = m.current;
    const target = latestMinimizedBase(m, ws) orelse return;
    const had_occupant_before = reconcile_tails.currentOccupied(m);
    restoreAllOnWs(m, ws);
    restoreAndFocus(m, target);
    if (model.coveringOccupantOn(m, m.current, .anchored_or_visible)) |occ| armFullscreenBarHideIfNeeded(m, occ, had_occupant_before);
}

fn restoreAndFocus(m: *model.Model, win: model.WindowId) void {
    const prep = focus.prepareAndSetFocus(m, win, .window_spawn);
    pipeline.reconcileGrabFocus(.{ .force_restack = true }, prep, .before, null);
}

pub const module: @import("window.contract").WindowModule = .{
    .name = "minimize",
    .init = init,
    .deinit = deinit,
    .resetForTests = resetForTests,
    .onWindowGone = onWindowGone,
    .serializeWindow = serializeWindow,
    .deserializeWindow = deserializeWindow,
    .hideWindow = minimize,
    .restoreWindow = restore,
    .restoreCandidateOn = restoreCandidate,
    .restoreOnWs = restoreAllOnWs,
    .latestHiddenOnWs = latestMinimizedBase,
    .isWindowHidden = isMinimized,
    .collectHiddenSet = collectHiddenSet,
    .minimizeWindow = minimizeWindow,
    .unminimize = unminimize,
    .unminimizeOrdered = unminimizeOrdered,
    .unminimizeAll = unminimizeAll,
};
