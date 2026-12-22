//! The usable-screen-area fact: tracks the bar/surface claim and dock struts that inset the work area.

const core = @import("core");
const model = @import("model");

pub const Edge = enum { top, bottom, left, right };

const Claim = struct { edge: Edge = .top, px: u16 = 0 };

var claim: ?Claim = null;

const max_dock_claims = 8;

pub const DockClaim = struct { win: core.WindowId = 0, left: u16 = 0, right: u16 = 0, top: u16 = 0, bottom: u16 = 0 };

var dock_claims: [max_dock_claims]?DockClaim = @splat(null);

var surface_win: ?core.WindowId = null;

pub fn setSurfaceWindow(win: core.WindowId) void {
    surface_win = win;
}

pub fn clearSurfaceWindow() void {
    surface_win = null;
}

pub fn surfaceWindow() ?core.WindowId {
    return surface_win;
}

pub fn isSurfaceWindow(win: core.WindowId) bool {
    return surface_win == win;
}

pub fn mappedSurfaceWindow() ?core.WindowId {
    if (claim == null) return null;
    return surface_win;
}

pub fn setClaim(edge: Edge, px: u16) void {
    claim = if (px == 0) null else .{ .edge = edge, .px = px };
}

pub fn releaseClaim() void {
    claim = null;
}

pub fn setDockClaim(win: core.WindowId, left: u16, right: u16, top: u16, bottom: u16) bool {
    if (left == 0 and right == 0 and top == 0 and bottom == 0) return releaseDockClaim(win);
    const next = DockClaim{ .win = win, .left = left, .right = right, .top = top, .bottom = bottom };
    if (dockSlot(win)) |i| {
        const old = dock_claims[i].?;
        dock_claims[i] = next;
        return old.left != left or old.right != right or old.top != top or old.bottom != bottom;
    }
    for (&dock_claims) |*slot| {
        if (slot.* == null) {
            slot.* = next;
            return true;
        }
    }
    // Table full: the window contributes no claim (documented above).
    return false;
}

fn dockSlot(win: core.WindowId) ?usize {
    for (&dock_claims, 0..) |*slot, i| {
        if (slot.*) |c| if (c.win == win) return i;
    }
    return null;
}

pub fn releaseDockClaim(win: core.WindowId) bool {
    const i = dockSlot(win) orelse return false;
    dock_claims[i] = null;
    return true;
}

pub fn dockClaimOf(win: core.WindowId) ?DockClaim {
    const i = dockSlot(win) orelse return null;
    return dock_claims[i];
}

fn inset(edge: Edge) u32 {
    var total: u32 = 0;
    if (claim) |c| {
        if (c.edge == edge) total += c.px;
    }
    for (dock_claims) |slot| {
        if (slot) |d| switch (edge) {
            .top => total += d.top,
            .bottom => total += d.bottom,
            .left => total += d.left,
            .right => total += d.right,
        };
    }
    return total;
}

pub fn workAreaFrom(screen_w: u32, screen_h: u32) model.Rect {
    const top = inset(.top);
    const bottom = inset(.bottom);
    const left = inset(.left);
    const right = inset(.right);
    return .{ .x = model.satI16(@intCast(@min(left, screen_w))), .y = model.satI16(@intCast(@min(top, screen_h))), .width = @intCast(screen_w -| left -| right), .height = @intCast(screen_h -| top -| bottom) };
}

pub fn workArea(screen: core.Screen) model.Rect {
    return workAreaFrom(screen.width_in_pixels, screen.height_in_pixels);
}
