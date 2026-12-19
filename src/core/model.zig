//! WM state + vocabulary (MVC): identifiers, value records, mask/tag helpers,
//! per-window store, workspace arrays, and pure state queries. No X11 or
//! feature imports; only the shared bounded shelf is imported. Single-threaded.
const builtin = @import("builtin");
const bounded = @import("bounded");
const std = @import("std");

/// Canonical X11 window id (`xcb_window_t`).
pub const WindowId = u32;

/// Canonical workspace id. `.index` is directly usable as an array index;
/// range validity is separate (`fromIndex` lenient, `fromIndexChecked` asserts).
pub const WorkspaceId = struct {
    index: u8,

    /// Lenient constructor for parser/restore paths; does not range-check.
    pub fn fromIndex(i: anytype) WorkspaceId {
        return .{ .index = @intCast(i) };
    }

    /// Asserts a valid workspace for internal values.
    pub fn fromIndexChecked(i: anytype) WorkspaceId {
        const ws: WorkspaceId = .{ .index = @intCast(i) };
        std.debug.assert(isValidWorkspaceIndex(ws.index));
        return ws;
    }

    /// True when this id names a workspace the model can hold.
    pub fn isValid(self: WorkspaceId) bool {
        return isValidWorkspaceIndex(self.index);
    }

    pub fn eql(self: WorkspaceId, other: WorkspaceId) bool {
        return self.index == other.index;
    }
};

/// State-layer alias of the canonical WorkspaceId.
pub const WSId = WorkspaceId;

/// Single validity notion for workspace indices across masks, arrays, and config.
pub fn isValidWorkspaceIndex(i: anytype) bool {
    return @as(usize, @intCast(i)) < max_workspaces;
}

/// Hard workspace ceiling (mask width and fixed-size tables depend on it).
pub const max_workspaces: usize = 64;

/// Maximum tiled windows per workspace (`tiled_order` capacity).
pub const max_tiled_windows: usize = 64;

/// Bounds on the primary-column width ratio.
pub const min_master_width: f32 = 0.05;

/// Primary-column width cap so the secondary column keeps some screen.
pub const max_master_width: f32 = 0.95;

/// Position and dimensions of a managed window, relative to the root window.
pub const Rect = struct {
    x: i16,
    y: i16,
    width: u16,
    height: u16,
    border_width: u16 = 0,

    pub inline fn eql(self: Rect, other: Rect) bool {
        return self.x == other.x and self.y == other.y and self.width == other.width and
            self.height == other.height and self.border_width == other.border_width;
    }

    /// Geometry comparison ignoring `border_width`.
    pub inline fn eqlGeom(self: Rect, other: Rect) bool {
        return self.x == other.x and self.y == other.y and self.width == other.width and
            self.height == other.height;
    }
};

/// Width/height without a position (resize-while-parked wire shape).
pub const Dims = struct {
    width: u16,
    height: u16,
};

/// Gap and border widths applied around a tiled window.
pub const Margins = struct {
    gap: u16 = 0,
    border: u16 = 0,
};

/// Twice the border width (the left+right / top+bottom inset).
pub inline fn doubledBorder(m: Margins) u16 {
    return 2 *| m.border;
}

/// Saturating i32 -> i16 coordinate clamp.
pub inline fn satI16(v: i32) i16 {
    return @intCast(std.math.clamp(v, std.math.minInt(i16), std.math.maxInt(i16)));
}

/// Centers `w`x`h` over `parent`, clamped to `bounds` (clamp wins over centering).
pub fn centerRectIn(parent: Rect, w: u16, h: u16, bounds: Rect) Rect {
    const bx: i32 = bounds.x;
    const by: i32 = bounds.y;
    const cx: i32 = @as(i32, parent.x) + @divTrunc(@as(i32, parent.width) - @as(i32, w), 2);
    const cy: i32 = @as(i32, parent.y) + @divTrunc(@as(i32, parent.height) - @as(i32, h), 2);
    const max_x: i32 = bx + @as(i32, bounds.width) - @as(i32, w);
    const max_y: i32 = by + @as(i32, bounds.height) - @as(i32, h);
    const x: i32 = if (max_x <= bx) bx else std.math.clamp(cx, bx, max_x);
    const y: i32 = if (max_y <= by) by else std.math.clamp(cy, by, max_y);
    return .{ .x = satI16(x), .y = satI16(y), .width = w, .height = h, .border_width = 0 };
}

/// Reinterprets a signed i16 coordinate as the u32 XCB configure value expects.
pub inline fn toXcbCoord(v: i16) u32 {
    return @bitCast(@as(i32, v));
}

/// Modulo-wraps `idx` by `dir` into [0, n); 0 for an empty range.
pub inline fn wrapIndex(idx: usize, dir: i32, n: usize) usize {
    if (n == 0) return 0;
    return @intCast(@mod(@as(i64, @intCast(idx)) + dir, @as(i64, @intCast(n))));
}

pub const Mask = u64;

comptime {
    if (max_workspaces > @bitSizeOf(Mask))
        @compileError("max_workspaces exceeds Mask bit width");
}

/// Mask bit for a valid workspace.
pub inline fn bit(ws: WSId) Mask {
    std.debug.assert(ws.isValid());
    return @as(Mask, 1) << @intCast(ws.index);
}

/// Whether `mask` carries the tag bit for `ws`.
pub inline fn maskedOn(mask: Mask, ws: WSId) bool {
    return mask & bit(ws) != 0;
}

pub const ALL_MASK: Mask = ~@as(Mask, 0);

/// Size-hints record and the only store.
pub const SizeHints = struct {
    /// Tiling does not enforce minimums; floating drag-resize does. Also the
    /// ICCCM increment-snap fallback base when PBaseSize is absent.
    min_width: u16 = 0,
    min_height: u16 = 0,
    max_width: u16 = 0, // PMaxSize limit
    max_height: u16 = 0,
    inc_width: u16 = 0, // PResizeInc: w = base_width + N * inc_width
    inc_height: u16 = 0,
    /// Snap origin for PResizeInc; 0 falls back to `min_width`. Not a floor.
    base_width: u16 = 0,
    base_height: u16 = 0,
    min_aspect: f32 = 0.0, // PAspect (dwm convention)
    max_aspect: f32 = 0.0,

    /// True when every field is zero (no constraints declared).
    pub fn isEmpty(self: SizeHints) bool {
        return self.min_width == 0 and self.min_height == 0 and
            self.max_width == 0 and self.max_height == 0 and
            self.inc_width == 0 and self.inc_height == 0 and
            self.base_width == 0 and self.base_height == 0 and
            self.min_aspect == 0.0 and self.max_aspect == 0.0;
    }

    /// Shrink-only PAspect fit into `1/min_aspect <= w/h <= max_aspect`.
    /// Both bounds are required (one bound alone returns size unchanged).
    pub fn aspectFit(self: SizeHints, w: u16, h: u16) struct { width: u16, height: u16 } {
        if (self.min_aspect <= 0.0 or self.max_aspect <= 0.0)
            return .{ .width = w, .height = h };
        const fw: f32 = @floatFromInt(w);
        const fh: f32 = @floatFromInt(h);
        var out_w = w;
        var out_h = h;
        // Cross-multiplied to avoid FP division; saturate before narrowing.
        if (fw > fh * self.max_aspect) {
            out_w = @min(roundAspectDim(fh * self.max_aspect), w);
        } else if (fh > fw * self.min_aspect) {
            out_h = @min(roundAspectDim(fw * self.min_aspect), h);
        }
        if (out_w == 0 and w > 0) out_w = 1;
        if (out_h == 0 and h > 0) out_h = 1;
        return .{ .width = out_w, .height = out_h };
    }
};

/// Rounds a non-negative aspect product, saturating to u16.
inline fn roundAspectDim(product: f32) u16 {
    if (!(product > 0.0)) return 0; // zero or NaN (defensive; ratios are > 0)
    const clamped = std.math.clamp(@round(product), 0.0, @as(f32, std.math.maxInt(u16)));
    return @intFromFloat(clamped);
}

/// Hard ceiling on distinct layouts (u8 registry index/override boundary).
pub const max_layouts = 256;

pub const LayoutParams = struct {
    /// Index into build-generated `tiling_modules`; registry-free model.
    kind: u8 = 0,
    variant_idx: u8 = 0,
    primary_width: f32 = 0.5,
    primary_count: u8 = 1,
    secondary_balance: f32 = 0,
    /// Model-owned viewport state; callers handle snap/clamp.
    viewport_offset: i32 = 0,
    viewport_prev_count: u32 = 0,
};

pub const BaseMode = union(enum) {
    /// Home membership is derived from the one `tiled_order` holding the window.
    tiled,
    floating: Rect,
};

/// Visibility pattern: present/layoutable, parked/hidden, or covering the screen.
pub const Presence = enum { present, parked, covering };

/// Restore order over minimized windows (fifo oldest-first, lifo newest-first).
pub const RestoreOrder = enum { lifo, fifo };

/// Partial floating geometry update; null leaves the current value.
pub const ConfigureReq = struct {
    x: ?i16 = null,
    y: ?i16 = null,
    width: ?u16 = null,
    height: ?u16 = null,
    border_width: ?u16 = null,
};

/// Outcome of honoring a configure request against a floating window record.
pub const HonorDecision = enum { geometry_applied, border_only, ignored };

/// Bounded sorted-key collection shared with the reconcile ledger.
pub const Store = bounded.Store;

/// Fixed capacities: state transitions never allocate.
pub const store_capacity = 128;

/// Primary-column cap: at most a quarter of the store capacity.
pub const max_primary_count = store_capacity / 4;

/// Clamps a configured primary count into [1, max_primary_count].
pub fn capPrimaryCount(count: u8) u8 {
    return std.math.clamp(count, 1, @as(u8, @intCast(max_primary_count)));
}
pub const mru_capacity = 16;
pub const max_tiled_per_ws = max_tiled_windows;

/// Lowest set bit in `m`, or null for the zero mask.
pub fn lowestBit(m: Mask) ?WSId {
    if (m == 0) return null;
    return WSId.fromIndex(@ctz(m));
}

const OrderList = bounded.BoundedList(WindowId, max_tiled_per_ws);
const MruList = bounded.BoundedList(WindowId, mru_capacity);
const StoreT = Store(WindowId, Entry, store_capacity);

/// Per-window store row: the vocabulary records the model holds for every
/// managed window.
pub const Entry = struct {
    mask: Mask,
    anchor: BaseMode,
    size_hints: SizeHints = .{},
    presence: Presence = .present,
    /// Workspace this window's covering intent anchors to; kept while parked.
    covering_ws: ?WSId = null,
};

pub const WsState = struct {
    tiled_order: OrderList = .{},
    focus_mru: MruList = .{}, // newest first (index 0), bounded at mru_capacity
    params: LayoutParams = .{},
};

/// Single runtime state struct; access workspaces directly via `m.ws[i]`.
pub const Model = struct {
    store: StoreT = .{},
    ws: [max_workspaces]WsState = @splat(WsState{}),
    current: WSId = WSId.fromIndex(0),
    focused: ?WindowId = null,
    all_view_active: bool = false,
    /// All-view's own tiling config, persisted across view toggles.
    all_view_params: LayoutParams = .{},
    all_view_params_seeded: bool = false,

    /// Params the shown view lays out with (all-view's copy when active).
    pub inline fn viewParams(self: *Model) *LayoutParams {
        return if (self.all_view_active) &self.all_view_params else &self.ws[self.current.index].params;
    }
    pub inline fn viewParamsConst(self: *const Model) *const LayoutParams {
        return if (self.all_view_active) &self.all_view_params else &self.ws[self.current.index].params;
    }
    /// Params to lay `ws` out with.
    pub inline fn paramsForWs(self: *const Model, ws: WSId) *const LayoutParams {
        if (self.all_view_active and ws.eql(self.current)) return &self.all_view_params;
        return &self.ws[ws.index].params;
    }
    /// Seeds all-view params from the current workspace once.
    pub fn seedAllViewParams(self: *Model) void {
        if (self.all_view_params_seeded) return;
        self.all_view_params = self.ws[self.current.index].params;
        self.all_view_params_seeded = true;
    }
    pub inline fn entry(self: *Model, win: WindowId) ?*Entry {
        return self.store.getPtr(win);
    }
};

/// Removes `win` from a bounded membership list.
pub fn removeValue(list: anytype, win: WindowId) void {
    _ = list.removeValue(win);
}

/// Workspace whose `tiled_order` holds `win`, or null. Lists are the single
/// source (no cached home); panics in Debug if single-membership breaks.
pub fn findHome(m: *const Model, win: WindowId) ?WSId {
    var found: ?WSId = null;
    for (0..m.ws.len) |i| {
        if (m.ws[i].tiled_order.indexOfScalar(win) == null) continue;
        // Single membership must hold; panic loudly in Debug if violated.
        if (builtin.mode == .debug) {
            if (found) |prev| std.debug.panic(
                "findHome: window 0x{x} listed on workspaces {d} and {d} (single-membership violated)",
                .{ win, prev.index, i },
            );
        }
        found = WSId.fromIndex(i);
    }
    return found;
}

/// Membership invariant: exactly one list holds a present/tiled window, and
/// every listed id exists in the store. Returns the first violation.
pub const InvariantViolation = error{
    StrandedWindow,
    DuplicateMembership,
    OrphanedListEntry,
};

pub fn checkInvariants(m: *const Model) InvariantViolation!void {
    for (0..m.store.count()) |i| {
        const it = m.store.at(i);
        if (it.val.anchor != .tiled or it.val.presence != .present) continue;
        var homes: usize = 0;
        for (&m.ws) |*s| {
            if (s.tiled_order.indexOfScalar(it.key) != null) homes += 1;
        }
        if (homes == 0) return error.StrandedWindow;
        if (homes > 1) return error.DuplicateMembership;
    }
    for (&m.ws) |*s| {
        for (s.tiled_order.constSlice()) |w| {
            if (!m.store.has(w)) return error.OrphanedListEntry;
        }
    }
}

/// Debug-only boundary check for single-writer membership invariants.
pub fn debugCheckInvariants(m: *const Model) void {
    if (builtin.mode != .debug) return;
    checkInvariants(m) catch |err| std.debug.panic(
        "model single-writer invariant violated: {s} (debug hook at reconcileGrab)",
        .{@errorName(err)},
    );
}

/// Tiled -> floating detach: seeds floating rect and drops home membership.
pub fn detachTiledToFloating(m: *Model, e: *Entry, win: WindowId, rect: Rect) void {
    if (findHome(m, win)) |home| removeValue(&m.ws[home.index].tiled_order, win);
    e.anchor = .{ .floating = rect };
}

pub fn visibleOn(m: *const Model, win: WindowId, ws: WSId) bool {
    const e = m.store.get(win) orelse return false;
    return visibleEntry(m, &e, ws);
}

/// Visible on `ws` when not parked and either all-view or mask includes `ws`.
pub inline fn visibleMasked(m: *const Model, presence: Presence, mask: Mask, ws: WSId) bool {
    if (presence == .parked) return false;
    return m.all_view_active or maskedOn(mask, ws);
}

/// Whether entry `e` is visible on `ws` (no store lookup).
pub inline fn visibleEntry(m: *const Model, e: *const Entry, ws: WSId) bool {
    return visibleMasked(m, e.presence, e.mask, ws);
}

/// Pinned when the mask carries all workspace bits.
pub inline fn isPinned(e: Entry) bool {
    return e.mask == ALL_MASK;
}

/// Floating window pinned to every workspace (stays above fullscreen cover).
pub inline fn isPinnedFloat(e: Entry) bool {
    return e.anchor == .floating and isPinned(e);
}

/// Whether `e` is tagged on `ws`.
pub inline fn taggedOn(e: Entry, ws: WSId) bool {
    return maskedOn(e.mask, ws);
}

/// Current workspace if tagged there, else lowest tagged workspace, else null.
pub fn preferredSeat(e: Entry, current: WSId) ?WSId {
    if (taggedOn(e, current)) return current;
    return lowestBit(e.mask);
}

/// Number of windows in tiled slots on `ws`.
pub fn tiledCountOnWs(m: *const Model, ws: WSId) usize {
    var buf: [store_capacity]WindowId = undefined;
    return tiledOrderOnWs(m, ws, &buf);
}

/// Fills `buf` with tiled windows laid out on `ws`, in slot order. Local
/// tagged members come first, then foreign pinned tiled windows, plus all
/// visible tiled windows while all-view is active.
pub fn tiledOrderOnWs(m: *const Model, ws: WSId, buf: []WindowId) usize {
    var n: usize = 0;
    for (m.ws[ws.index].tiled_order.constSlice()) |w| {
        if (n == buf.len) break;
        const e = m.store.get(w) orelse continue;
        if (!taggedOn(e, ws)) continue;
        buf[n] = w;
        n += 1;
    }
    var it = m.store.iterator();
    while (it.next()) |row| {
        if (n == buf.len) break;
        const e = row.val;
        if (e.anchor != .tiled or e.presence != .present) continue;
        if (!isPinned(e.*) and !m.all_view_active) continue;
        if (m.ws[ws.index].tiled_order.indexOfScalar(row.key) != null) continue;
        buf[n] = row.key;
        n += 1;
    }
    return n;
}

/// Workspace `win`'s covering intent anchors to (kept even while parked).
pub fn coveringWsOf(m: *const Model, win: WindowId) ?WSId {
    const e = m.store.get(win) orelse return null;
    return e.covering_ws;
}

/// Whether `win` holds covering intent.
pub inline fn isCovering(m: *const Model, win: WindowId) bool {
    return coveringWsOf(m, win) != null;
}

/// Whether `win`'s covering capture targets `ws` (ignores visibility).
pub fn isCoveringOn(m: *const Model, win: WindowId, ws: WSId) bool {
    const fws = coveringWsOf(m, win) orelse return false;
    return fws.eql(ws);
}

/// Rule deciding workspace occupancy for a covering window:
pub const OccupantRule = enum {
    /// Anchor OR visibility union (reconciler rule and border sweep table).
    anchored_or_visible,
    /// Anchor AND visibility (current screen-owner query).
    anchored_and_visible,
};

/// Covering occupant owning `ws` under the given rule (single scan; no
/// anchor assertion because intermediate states are allowed here).
pub fn coveringOccupantOn(m: *const Model, ws: WSId, rule: OccupantRule) ?WindowId {
    var it = m.store.iterator();
    while (it.next()) |row| {
        if (row.val.presence != .covering) continue;
        switch (rule) {
            .anchored_or_visible => {
                const anchored = if (row.val.covering_ws) |cws| cws.eql(ws) else false;
                if (anchored or visibleEntry(m, row.val, ws)) return row.key;
            },
            .anchored_and_visible => {
                const cws = row.val.covering_ws orelse continue;
                if (!cws.eql(ws)) continue;
                if (!visibleEntry(m, row.val, ws)) continue;
                return row.key;
            },
        }
    }
    return null;
}

/// Fills `buf` with each workspace's covering occupant in one store pass.
pub fn coveringOccupants(m: *const Model, buf: []?WindowId) void {
    if (builtin.mode == .debug) assertOneAnchorPerWs(m);
    for (buf) |*slot| slot.* = null;
    var it = m.store.iterator();
    while (it.next()) |row| {
        if (row.val.presence != .covering) continue;
        if (row.val.covering_ws) |cws| {
            if (cws.index < buf.len and buf[cws.index] == null) buf[cws.index] = row.key;
        }
        // Visible workspaces are owned too; keep earlier store-order winner.
        for (buf, 0..) |*slot, i| {
            if (slot.* != null) continue;
            if (visibleEntry(m, row.val, WSId.fromIndex(i))) slot.* = row.key;
        }
    }
}

/// Debug-only: no two covering entries may share `covering_ws`.
fn assertOneAnchorPerWs(m: *const Model) void {
    if (builtin.mode != .debug) return;
    var anchored: [max_workspaces]?WindowId = @splat(null);
    var it = m.store.iterator();
    while (it.next()) |row| {
        if (row.val.presence != .covering) continue;
        const cws = row.val.covering_ws orelse continue;
        if (cws.index >= anchored.len) continue; // WSId.fromIndex is lenient
        if (anchored[cws.index]) |prev| std.debug.panic(
            "two anchored covering occupants on workspace {d}: 0x{x} and 0x{x} (single-anchor rule violated)",
            .{ cws.index, prev, row.key },
        );
        anchored[cws.index] = row.key;
    }
}
