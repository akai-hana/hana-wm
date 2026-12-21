//! Reconciler: computes desired state per stored window and sends only deltas
//! against the sent ledger (sink.zig dispatches, requests.zig holds raw XCB).
//!
//! Visible sends are ordered map -> pixel -> geometry, with stack mode and border
//! width folded into one configure. Parked windows get one merged park request.
//! Floats are re-asserted above tiled windows by replaying the ledger's float
//! raise order (bottom first); pinned floats stay above fullscreen covers.
//! `Opts.resize_parked` (bar visibility toggle) resizes off-workspace parked
//! windows under the current workarea.

const std = @import("std");
const model = @import("model");
const log = std.log.scoped(.reconcile);
const port = @import("layout_port");
const layout = @import("layout_provider").provider;
const trace = @import("trace");
const sink = @import("sink");

/// What was last sent per window (diff base, not server truth). `bw`/`pixel`
/// survive a park so unpark does not see a spuriously changed border.
const SentEntry = struct {
    rect: model.Rect,
    has_rect: bool = false,
    parked: bool = false,
    bw: u16 = 0,
    pixel: u32 = 0,
    /// Client moved itself while parked; forces a re-park instead of elision.
    parked_dirty: bool = false,

    fn blank() SentEntry {
        return .{ .rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 } };
    }
};

const State = struct {
    sent: model.Store(model.WindowId, SentEntry, model.store_capacity) = .{},
    /// Float raise order: index 0 bottom-most, `float_len - 1` top-most.
    float_order: [model.store_capacity]model.WindowId = undefined,
    float_len: usize = 0,
};

var st: State = .{};

pub fn init() void {
    st = .{};
}

pub fn sentGet(win: model.WindowId) ?SentEntry {
    return st.sent.get(win);
}

pub fn sentGetOrPut(win: model.WindowId) ?*SentEntry {
    if (st.sent.getPtr(win)) |r| return r;
    return st.sent.put(win, SentEntry.blank()) catch null;
}

/// Drop a window's ledger record and float slot (X ids recycle).
pub fn forget(win: model.WindowId) void {
    _ = st.sent.remove(win);
    if (floatIndexOf(win)) |i| floatRemoveAt(i);
}

/// Marks a parked window dirty after a client self-move (managed windows only).
pub fn markParkedDirty(win: model.WindowId) void {
    const e = st.sent.getPtr(win) orelse return;
    if (e.parked) e.parked_dirty = true;
}

pub fn markSentBorderWidth(win: model.WindowId, w: u16) void {
    const gop = sentGetOrPut(win) orelse return;
    gop.bw = w;
}

/// Records `pixel` and reports whether to send: dedup only after `has_rect`
/// (a black border must still be sent once); ledger-full sends anyway.
pub fn markSentBorderPixelIfChanged(win: model.WindowId, pixel: u32) bool {
    const gop = sentGetOrPut(win) orelse return true;
    if (gop.has_rect and gop.pixel == pixel) return false;
    gop.pixel = pixel;
    return true;
}

pub fn markSentVisible(e: *SentEntry, rect: model.Rect, bw: u16, pixel: u32) void {
    e.* = .{ .rect = rect, .has_rect = true, .parked = false, .bw = bw, .pixel = pixel };
}

fn visibleSent(win: model.WindowId) ?*const SentEntry {
    const e = st.sent.getPtr(win) orelse return null;
    if (!e.has_rect or e.parked) return null;
    return e;
}

pub fn lastRectFor(win: model.WindowId) ?model.Rect {
    const e = visibleSent(win) orelse return null;
    return e.rect;
}

pub fn lastBorderWidthFor(win: model.WindowId) ?u16 {
    const e = visibleSent(win) orelse return null;
    return e.bw;
}

fn floatIndexOf(win: model.WindowId) ?usize {
    for (st.float_order[0..st.float_len], 0..) |w, i| {
        if (w == win) return i;
    }
    return null;
}

fn floatRemoveAt(i: usize) void {
    const tail = st.float_len - i - 1;
    if (tail > 0) std.mem.copyForwards(
        model.WindowId,
        st.float_order[i .. i + tail],
        st.float_order[i + 1 .. st.float_len],
    );
    st.float_len -= 1;
}

/// Moves `win` to the top of the float raise order; full table drops oldest.
pub fn floatRaise(win: model.WindowId) void {
    if (floatIndexOf(win)) |i| floatRemoveAt(i);
    if (st.float_len == model.store_capacity) floatRemoveAt(0);
    st.float_order[st.float_len] = win;
    st.float_len += 1;
}

const blank_sent: SentEntry = SentEntry.blank();
var trace_buf: [96]u8 = undefined;

pub const Ctx = struct {
    sink: sink.Sink,
    screen: model.Rect,
    /// Screen minus bar (usable_area.workArea), used for tiled geometry.
    workarea: model.Rect,
    env: port.Env = .{},
    color_of: *const fn (model.WindowId, *const model.Model) u32,
    bar_win: ?model.WindowId = null,
    layout_active: bool = true,
};

pub const Opts = struct {
    force_restack: bool = false,
    /// Size-only resize of offscreen windows of other workspaces under the
    /// current workarea; armed only by the bar visibility toggle.
    resize_parked: bool = false,
};

/// Drag-tick fast path: sends only geometry for the dragged floating window.
pub fn reconcileDragTick(m: *const model.Model, snk: sink.Sink, win: model.WindowId) void {
    const e = m.store.get(win) orelse return;
    if (e.presence != .present) return;
    const rect: model.Rect = switch (e.anchor) {
        .floating => |r| r,
        .tiled => return,
    };
    snk.configure(win, .{ .rect = rect });
    // Flush immediately so clients (e.g. mpv) can recreate swapchains per resize.
    snk.flush();
    const gop = sentGetOrPut(win) orelse return;
    markSentVisible(gop, rect, gop.bw, gop.pixel);
}

const Plan = struct {
    fs_win: ?model.WindowId = null,
    placements: port.List = .{},
    /// Store slot -> placement index, or null (O(1) lookup in the send loop).
    pl_of_slot: [model.store_capacity]?usize = @splat(null),
};

pub fn run(m: *const model.Model, ctx: *Ctx, opts: Opts) void {
    var plan: Plan = .{};
    computeLayoutForWs(m, ctx, &plan, m.current);
    var winner = seedWinner(m, &plan);
    const reassert = sendAll(m, ctx, opts, &plan, &winner);
    if (reassert) reassertFloats(m, ctx, plan.fs_win);
    if (opts.resize_parked) resizeParkedForWorkspaces(m, ctx);
    // Raise bar after re-assert so floats never bury it. Caller owns flushing.
    if (opts.force_restack) {
        if (ctx.bar_win) |bar| ctx.sink.stackOnly(bar, .above);
    }
}

fn computeLayoutForWs(m: *const model.Model, ctx: *Ctx, plan: *Plan, ws: model.WSId) void {
    const wa = ctx.workarea;
    plan.fs_win = model.coveringOccupantOn(m, ws, .anchored_or_visible);
    const params = m.paramsForWs(ws);
    if (plan.fs_win != null) return;

    var order_buf: [model.store_capacity]model.WindowId = undefined;
    // Local tiled members plus pinned windows homed elsewhere.
    const n = model.tiledOrderOnWs(m, ws, &order_buf);
    if (n == 0) return;
    var hints_buf: [model.store_capacity]model.SizeHints = undefined;
    for (order_buf[0..n], 0..) |w, i| {
        const slot = m.store.indexOf(w) orelse continue;
        if (plan.pl_of_slot[slot] == null) plan.pl_of_slot[slot] = i;
        hints_buf[i] = m.store.at(slot).val.size_hints;
    }
    // No layout provider or inactive: every window floats at workarea.
    if (layout.count == 0 or !ctx.layout_active) {
        for (order_buf[0..n]) |w| {
            _ = plan.placements.append(.{ .win = w, .rect = wa, .visible = true });
        }
        return;
    }
    const req: port.Request = .{ .order = order_buf[0..n], .params = params, .workarea = wa, .hints = hints_buf[0..n], .focused = m.focused, .env = ctx.env };
    layout.compute(params.kind, &req, &plan.placements);
}

/// Size-only resize of other workspaces' offscreen windows under the current
/// workarea. Skips current ws, covered workspaces, visible windows, and
/// ledger-matching sizes; updates ledger size in place without unparking.
fn resizeParkedForWorkspaces(m: *const model.Model, ctx: *Ctx) void {
    var plan: Plan = .{};
    for (0..model.max_workspaces) |i| {
        const ws = model.WSId.fromIndex(i);
        if (ws.eql(m.current)) continue;
        if (model.tiledCountOnWs(m, ws) == 0) continue;
        if (model.coveringOccupantOn(m, ws, .anchored_or_visible) != null) continue;
        plan.placements = .{};
        plan.pl_of_slot = @splat(null);
        computeLayoutForWs(m, ctx, &plan, ws);
        for (plan.placements.constSlice()) |pl| {
            const slot = m.store.indexOf(pl.win) orelse continue;
            const e = m.store.at(slot).val;
            if (model.visibleEntry(m, e, m.current)) continue;
            if (e.presence != .present) continue;
            const last = sentGet(pl.win) orelse continue;
            if (last.has_rect and last.rect.width == pl.rect.width and
                last.rect.height == pl.rect.height) continue;
            ctx.sink.configure(pl.win, .{ .size = .{ .width = pl.rect.width, .height = pl.rect.height } });
            if (sentGetOrPut(pl.win)) |g| {
                if (g.has_rect) {
                    g.rect.width = pl.rect.width;
                    g.rect.height = pl.rect.height;
                }
            }
        }
    }
}

fn seedWinner(m: *const model.Model, plan: *const Plan) ?model.WindowId {
    if (plan.fs_win) |fs| return fs;
    const f = m.focused orelse return null;
    const slot = m.store.indexOf(f) orelse return null;
    const fe = m.store.at(slot).val;
    const placement = placementOfSlot(&plan.placements, &plan.pl_of_slot, slot);
    const on_cur = model.visibleEntry(m, fe, m.current);
    if (fe.presence == .present and desireIsNonParked(fe, plan.fs_win, placement, false, on_cur))
        return f;
    return null;
}

fn sendAll(m: *const model.Model, ctx: *Ctx, opts: Opts, plan: *const Plan, winner: *?model.WindowId) bool {
    const fs_win = plan.fs_win;
    const placements = &plan.placements;
    const pl_of_slot = &plan.pl_of_slot;
    const tracing_enabled = trace.enabled();
    const count = m.store.count();
    var ledger_overflow = false;
    var reassert = false;
    var saw_visible_float = false;

    for (0..count) |i| {
        const it = m.store.at(i);
        const win = it.key;
        const e: *const model.Entry = it.val;
        const gop = sentGetOrPut(win);
        const last: *const SentEntry = if (gop) |g| g else &blank_sent;
        const is_fs = win == fs_win;
        const on_current = model.visibleEntry(m, e, m.current);
        if (e.presence == .present and e.anchor == .floating and on_current)
            saw_visible_float = true;
        const definitely_parked_desire = e.presence == .parked or !on_current;
        // Parked fast path: dirty parked windows must be sent again to stay offscreen.
        if (!is_fs and definitely_parked_desire and last.parked and !last.parked_dirty) continue;

        const placement = if (e.anchor == .tiled) placementOfSlot(placements, pl_of_slot, i) else null;
        const desire = computeDesire(m, ctx, e, win, fs_win, placement, winner, last, on_current);
        const rect = desire.rect;
        const bw = desire.bw;
        const pixel = desire.pixel;
        const parked = desire.parked;
        const is_winner = winner.* == win;
        const tracing = tracing_enabled and trace.watches(win);

        if (parked) {
            if (!last.parked or last.parked_dirty) {
                if (tracing) trace.outbound(win, "park", "unpark-then-park");
                // Fresh redirected windows must be mapped before parking or focus fails.
                if (!last.has_rect and !last.parked) ctx.sink.map(win);
                ctx.sink.park(win);
            } else if (tracing) trace.outbound(win, "park-elided", "already parked");
        } else {
            const p = planShow(last, rect, bw, pixel, is_winner, opts.force_restack);
            const covering = e.presence == .covering;
            switch (e.anchor) {
                .floating => {
                    if (p.raise) floatRaise(win);
                    if (p.first_send or p.unpark or (covering and p.raise)) reassert = true;
                },
                .tiled => if (p.raise or p.first_send) {
                    reassert = true;
                },
            }
            if (p.need_map) {
                if (tracing) trace.outbound(win, "map", "");
                ctx.sink.map(win);
            }
            if (p.need_pixel) {
                if (tracing) trace.outbound(win, "border_pixel", "");
                ctx.sink.borderPixel(win, pixel);
            }
            if (p.need_bw or p.need_geom) {
                if (tracing) {
                    const stack = if (p.raise) "above" else "-";
                    const text = if (p.need_geom)
                        if (p.need_bw)
                            std.fmt.bufPrint(&trace_buf, "{d}x{d}+{d}+{d} bw={d} stack={s}", .{ rect.width, rect.height, rect.x, rect.y, bw, stack }) catch "rect"
                        else
                            std.fmt.bufPrint(&trace_buf, "{d}x{d}+{d}+{d} stack={s}", .{ rect.width, rect.height, rect.x, rect.y, stack }) catch "rect"
                    else
                        std.fmt.bufPrint(&trace_buf, "bw={d} stack={s}", .{ bw, stack }) catch "bw";
                    trace.outbound(win, "configure", text);
                }
                ctx.sink.configure(win, .{
                    .rect = if (p.need_geom) rect else null,
                    .bw = if (p.need_bw) bw else null,
                    .stack = if (p.raise) .above else null,
                });
            }
        }

        if (gop) |g| {
            if (parked) g.parked = true else markSentVisible(g, rect, bw, pixel);
            g.parked_dirty = false;
        } else ledger_overflow = true;
    }
    if (ledger_overflow) log.err("reconcile: ledger full; some sends applied, records lost", .{});
    return reassert and saw_visible_float;
}

const ShowPlan = struct {
    first_send: bool,
    unpark: bool,
    raise: bool,
    need_map: bool,
    need_bw: bool,
    need_pixel: bool,
    need_geom: bool,
};

fn planShow(last: *const SentEntry, rect: model.Rect, bw: u16, pixel: u32, is_winner: bool, force_restack: bool) ShowPlan {
    const first_send = !last.has_rect;
    const moved = first_send or !last.rect.eqlGeom(rect);
    const unpark = last.parked;
    const raise = is_winner and (moved or unpark or force_restack);
    return .{
        .first_send = first_send,
        .unpark = unpark,
        .raise = raise,
        .need_map = first_send or unpark,
        .need_bw = !last.has_rect or last.bw != bw,
        .need_pixel = !last.has_rect or last.pixel != pixel,
        .need_geom = moved or unpark or raise,
    };
}

/// Replay float raise order bottom-first above tiled windows (under a fullscreen
/// winner only pinned floats). Adopts unseen floats first.
fn reassertFloats(m: *const model.Model, ctx: *Ctx, fs_win: ?model.WindowId) void {
    const count = m.store.count();
    for (0..count) |i| {
        const it = m.store.at(i);
        if (!inFloatLayer(m, it.val, it.key, fs_win)) continue;
        if (floatIndexOf(it.key) == null) floatRaise(it.key);
    }
    for (st.float_order[0..st.float_len]) |win| {
        const slot = m.store.indexOf(win) orelse continue;
        if (!inFloatLayer(m, m.store.at(slot).val, win, fs_win)) continue;
        ctx.sink.stackOnly(win, .above);
    }
}

fn inFloatLayer(m: *const model.Model, e: *const model.Entry, win: model.WindowId, fs_win: ?model.WindowId) bool {
    if (e.presence != .present or e.anchor != .floating) return false;
    if (!model.visibleEntry(m, e, m.current)) return false;
    if (fs_win) |fs| return win != fs and model.isPinnedFloat(e.*);
    return true;
}

/// Best known live geometry: floating rect, else last visible sent rect.
pub fn truthRect(m: *const model.Model, win: model.WindowId) ?model.Rect {
    const e = m.store.get(win) orelse return null;
    if (e.presence == .present and e.anchor == .floating) return e.anchor.floating;
    return lastRectFor(win);
}

const Desire = struct { rect: model.Rect, bw: u16, pixel: u32, parked: bool };

fn markParked(bw: *u16, pixel: *u32, parked: *bool) void {
    bw.* = 0;
    pixel.* = 0;
    parked.* = true;
}

/// True when a `.present` entry stays non-parked on the current workspace:
/// pinned floats above a cover; otherwise floating visibility or a visible
/// tiled placement (or kept rect for multi-tag orphans).
fn desireIsNonParked(
    e: *const model.Entry,
    fs_win: ?model.WindowId,
    placement: ?port.Placement,
    has_kept_rect: bool,
    on_current: bool,
) bool {
    if (fs_win != null) return model.isPinnedFloat(e.*) and on_current;
    return switch (e.anchor) {
        .floating => on_current,
        .tiled => if (placement) |p| p.visible else (on_current and has_kept_rect),
    };
}

fn computeDesire(
    m: *const model.Model,
    ctx: *Ctx,
    e: *const model.Entry,
    win: model.WindowId,
    fs_win: ?model.WindowId,
    placement: ?port.Placement,
    winner: *?model.WindowId,
    last: *const SentEntry,
    on_current: bool,
) Desire {
    var rect: model.Rect = port.parked_rect;
    var bw: u16 = ctx.env.margins.border;
    var pixel: u32 = ctx.color_of(win, m);
    var parked = false;

    switch (e.presence) {
        // Parked entries park; covering winner owns screen borderless;
        // covering siblings park (borders preserved for exit replay).
        .parked, .covering => {
            if (e.presence == .parked or fs_win == null) {
                markParked(&bw, &pixel, &parked);
            } else if (win == fs_win) {
                rect = ctx.screen;
                bw = 0;
                pixel = 0;
            } else parked = true;
        },
        // Covered siblings park (geometry preserved) except pinned floats.
        .present => {
            parked = !desireIsNonParked(e, fs_win, placement, last.has_rect, on_current);
            switch (e.anchor) {
                .floating => |r| rect = r,
                .tiled => if (placement) |p| {
                    rect = p.rect;
                } else if (on_current and last.has_rect) {
                    rect = last.rect;
                } else markParked(&bw, &pixel, &parked),
            }
        },
    }
    // Fallback winner: first non-parked desire in store order.
    if (winner.* == null and !parked) winner.* = win;
    return .{ .rect = rect, .bw = bw, .pixel = pixel, .parked = parked };
}

fn placementOfSlot(
    placements: *const port.List,
    pl_of_slot: *const [model.store_capacity]?usize,
    slot: usize,
) ?port.Placement {
    const idx = pl_of_slot[slot] orelse return null;
    const slice = placements.constSlice();
    if (idx >= slice.len) return null;
    return slice[idx];
}
