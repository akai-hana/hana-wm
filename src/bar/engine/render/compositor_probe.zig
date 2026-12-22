//! Compositor selection probe with exponential backoff for ARGB bar surfaces.

const std = @import("std");
const core = @import("core");
const atoms = @import("atoms");

fn compositorActive(conn: core.Connection) bool {
    const atom = atoms.getAtomCached("_NET_WM_CM_S0") orelse return false;
    const owner_cookie = core.xcb.xcb_get_selection_owner(conn, atom);
    const owner_reply = core.xcb.xcb_get_selection_owner_reply(conn, owner_cookie, null) orelse return false;
    defer std.c.free(owner_reply);
    return owner_reply.*.owner != 0;
}

pub const compositor_probe_initial_ms: i32 = 100;
pub const compositor_probe_max_ms: i32 = 1000;

pub fn nextCompositorProbeMs(current: i32) i32 {
    return @min(current *| 2, compositor_probe_max_ms);
}

pub const CompositorProbe = struct {
    conn: core.Connection,
    composited: bool = false,
    probe_at_ms: i64 = 0,
    interval_ms: i32 = compositor_probe_initial_ms,

    pub fn init(conn: core.Connection) CompositorProbe {
        var probe: CompositorProbe = .{ .conn = conn };
        probe.composited = compositorActive(conn);
        if (!probe.composited) probe.schedule(core.monotonicMs());
        return probe;
    }

    fn schedule(self: *CompositorProbe, now_ms: i64) void {
        self.probe_at_ms = now_ms + self.interval_ms;
    }

    pub fn refresh(self: *CompositorProbe) bool {
        const now = compositorActive(self.conn);
        if (now == self.composited) return false;
        self.composited = now;
        if (!now) {
            // A stopped compositor can start again: restart the short cadence.
            self.interval_ms = compositor_probe_initial_ms;
            self.schedule(core.monotonicMs());
        }
        return true;
    }

    pub fn timeoutMs(self: *const CompositorProbe) ?i32 {
        if (self.composited) return null;
        const remaining = self.probe_at_ms - core.monotonicMs();
        return @intCast(std.math.clamp(remaining, 0, std.math.maxInt(i32)));
    }

    pub fn maybeRefresh(self: *CompositorProbe) bool {
        if (self.composited) return false;
        const now = core.monotonicMs();
        if (now < self.probe_at_ms) return false;
        if (compositorActive(self.conn)) {
            self.composited = true;
            return true;
        }
        self.interval_ms = nextCompositorProbeMs(self.interval_ms);
        self.schedule(now);
        return false;
    }
};
