//! The send seam: the interface every optional subsystem emits requests through without naming raw XCB calls.

const std = @import("std");
const core = @import("core");
const xcb = core.xcb;
// Offscreen positioning: windows on inactive workspaces are parked here so
// they are hidden WITHOUT being unmapped (unmapping causes some apps to pause).
//
// X11's ConfigureWindow encodes x/y as INT16, so -32768 is the hard floor.
// -4000 would only clear a single 3840px display; -30000 clears any realistic
// combined desktop with floor headroom.
pub const offscreen_x_position: i32 = -30000;
const log = std.log.scoped(.sink);

const model = @import("model");
const requests = @import("requests");
pub const Stack = enum { above };

const ConfigureWire = struct { mask: u16, values: [6]u32 };

pub fn configureWire(c: Configure) ConfigureWire {
    // `rect` and `size` are mutually exclusive wire shapes; a caller setting
    // both would silently drop `size` in the else-if below.
    std.debug.assert(c.rect == null or c.size == null);
    var mask: u16 = 0;
    var values = [_]u32{ 0, 0, 0, 0, 0, 0 };
    var n: usize = 0;
    if (c.rect) |r| {
        mask |= xcb.XCB_CONFIG_WINDOW_X | xcb.XCB_CONFIG_WINDOW_Y | xcb.XCB_CONFIG_WINDOW_WIDTH | xcb.XCB_CONFIG_WINDOW_HEIGHT;
        values[n] = model.toXcbCoord(r.x);
        values[n + 1] = model.toXcbCoord(r.y);
        values[n + 2] = r.width;
        values[n + 3] = r.height;
        n += 4;
    } else if (c.size) |d| {
        mask |= xcb.XCB_CONFIG_WINDOW_WIDTH | xcb.XCB_CONFIG_WINDOW_HEIGHT;
        values[n] = d.width;
        values[n + 1] = d.height;
        n += 2;
    }
    if (c.bw) |bw| {
        mask |= xcb.XCB_CONFIG_WINDOW_BORDER_WIDTH;
        values[n] = bw;
        n += 1;
    }
    if (c.stack) |s| {
        mask |= xcb.XCB_CONFIG_WINDOW_STACK_MODE;
        values[n] = stackMode(s);
        n += 1;
    }
    return .{ .mask = mask, .values = values };
}

pub fn stateReplyUsable(prop_type: u32, format: u8) bool {
    if (prop_type == xcb.XCB_ATOM_NONE) return format == 0;
    return prop_type == xcb.XCB_ATOM_ATOM and format == 32;
}

pub const StateWrite = enum { write, noop, skip_oversize, skip_capacity };

pub fn planStateWrite(bytes_after: u32, has_atom: bool, add: bool, count: usize, capacity: usize) StateWrite {
    if (bytes_after != 0) return .skip_oversize;
    const membership_changes = if (add) !has_atom else has_atom;
    if (!membership_changes) return .noop;
    if (add and count >= capacity) return .skip_capacity;
    return .write;
}

pub const Configure = struct { rect: ?model.Rect = null, size: ?model.Dims = null, bw: ?u16 = null, stack: ?Stack = null };

pub const Sink = struct {
    ptr: *anyopaque,
    vt: *const VTable,

    const VTable = struct {
        map: *const fn (*anyopaque, model.WindowId) void,
        configure: *const fn (*anyopaque, model.WindowId, Configure) void,
        border_pixel: *const fn (*anyopaque, model.WindowId, u32) void,
        park: *const fn (*anyopaque, model.WindowId) void,
        stack_only: *const fn (*anyopaque, model.WindowId, Stack) void,
        set_state_atom: *const fn (*anyopaque, model.WindowId, u32, u32, bool) void,
        flush: *const fn (*anyopaque) void,
        grab_server: *const fn (*anyopaque) void,
        ungrab_and_flush: *const fn (*anyopaque) void,
    };

    pub inline fn map(self: Sink, win: model.WindowId) void {
        self.vt.map(self.ptr, win);
    }
    pub inline fn configure(self: Sink, win: model.WindowId, c: Configure) void {
        self.vt.configure(self.ptr, win, c);
    }
    pub inline fn borderPixel(self: Sink, win: model.WindowId, pixel: u32) void {
        self.vt.border_pixel(self.ptr, win, pixel);
    }
    pub inline fn park(self: Sink, win: model.WindowId) void {
        self.vt.park(self.ptr, win);
    }
    pub inline fn stackOnly(self: Sink, win: model.WindowId, s: Stack) void {
        self.vt.stack_only(self.ptr, win, s);
    }
    pub inline fn setStateAtom(self: Sink, win: model.WindowId, state_atom: u32, atom: u32, add: bool) void {
        self.vt.set_state_atom(self.ptr, win, state_atom, atom, add);
    }
    pub inline fn flush(self: Sink) void {
        self.vt.flush(self.ptr);
    }
    pub inline fn grabServer(self: Sink) void {
        self.vt.grab_server(self.ptr);
    }
    pub inline fn ungrabAndFlush(self: Sink) void {
        self.vt.ungrab_and_flush(self.ptr);
    }
};

pub const XcbSink = struct {
    conn: core.Connection,

    pub fn sink(self: *XcbSink) Sink {
        return .{ .ptr = self, .vt = &xcb_vtable };
    }

    inline fn fromPtr(ptr: *anyopaque) *XcbSink {
        return @ptrCast(@alignCast(ptr));
    }

    fn mapShim(ptr: *anyopaque, win: u32) void {
        _ = xcb.xcb_map_window(XcbSink.fromPtr(ptr).conn, win);
    }

    fn configureShim(ptr: *anyopaque, win: u32, c: Configure) void {
        const w = configureWire(c);
        // All-zero mask: a no-op request at best, a protocol error at worst.
        if (w.mask == 0) return;
        _ = xcb.xcb_configure_window(XcbSink.fromPtr(ptr).conn, win, w.mask, &w.values);
    }

    fn borderPixelShim(ptr: *anyopaque, win: u32, pixel: u32) void {
        requests.setBorderPixel(XcbSink.fromPtr(ptr).conn, win, pixel);
    }

    fn parkShim(ptr: *anyopaque, win: u32) void {
        _ = xcb.xcb_configure_window(XcbSink.fromPtr(ptr).conn, win, xcb.XCB_CONFIG_WINDOW_X | xcb.XCB_CONFIG_WINDOW_STACK_MODE, &[_]u32{ @bitCast(offscreen_x_position), xcb.XCB_STACK_MODE_BELOW });
    }

    fn stackOnlyShim(ptr: *anyopaque, win: u32, s: Stack) void {
        switch (s) {
            .above => requests.raiseWindow(XcbSink.fromPtr(ptr).conn, win),
        }
    }

    const max_ewmh_states = 64;

    fn setStateAtomShim(ptr: *anyopaque, win: u32, state_atom: u32, atom: u32, add: bool) void {
        const conn = XcbSink.fromPtr(ptr).conn;

        var state_atoms: [max_ewmh_states]u32 = undefined;
        var count: usize = 0;
        var has_atom = false;
        var bytes_after: u32 = 0;
        const get_cookie = xcb.xcb_get_property(conn, 0, win, state_atom, xcb.XCB_ATOM_ATOM, 0, state_atoms.len);
        const reply = xcb.xcb_get_property_reply(conn, get_cookie, null) orelse {
            log.warn("_NET_WM_STATE read on 0x{x} failed; skipping state-atom update", .{win});
            return;
        };
        defer std.c.free(reply);
        if (!stateReplyUsable(reply.*.type, reply.*.format)) {
            log.warn("_NET_WM_STATE on 0x{x} has unexpected type {d}/format {d}; skipping state-atom update", .{ win, reply.*.type, reply.*.format });
            return;
        }
        if (reply.*.format == 32) {
            bytes_after = reply.*.bytes_after;
            if (bytes_after == 0) {
                const raw = xcb.xcb_get_property_value(reply) orelse return;
                const n: usize = @intCast(reply.*.value_len);
                const existing = @as([*]const u32, @ptrCast(@alignCast(raw)))[0..@min(n, state_atoms.len)];
                for (existing) |a| {
                    if (a == atom) {
                        has_atom = true;
                        continue;
                    }
                    if (a == 0) continue;
                    state_atoms[count] = a;
                    count += 1;
                }
            }
        }

        switch (planStateWrite(bytes_after, has_atom, add, count, state_atoms.len)) {
            .noop => return,
            .skip_oversize => {
                log.warn("_NET_WM_STATE on 0x{x} exceeds {d} atoms; skipping state-atom update", .{ win, max_ewmh_states });
                return;
            },
            .skip_capacity => {
                log.warn("_NET_WM_STATE on 0x{x} holds {d} atoms; cannot add without corrupting the list", .{ win, max_ewmh_states });
                return;
            },
            .write => {},
        }

        if (add) {
            state_atoms[count] = atom;
            count += 1;
        }

        _ = xcb.xcb_change_property(conn, xcb.XCB_PROP_MODE_REPLACE, win, state_atom, xcb.XCB_ATOM_ATOM, 32, @intCast(count), if (count > 0) &state_atoms else null);
    }

    fn flushShim(ptr: *anyopaque) void {
        _ = xcb.xcb_flush(XcbSink.fromPtr(ptr).conn);
    }

    fn grabShim(ptr: *anyopaque) void {
        requests.grabServer(XcbSink.fromPtr(ptr).conn);
    }

    fn ungrabAndFlushShim(ptr: *anyopaque) void {
        requests.ungrabAndFlush(XcbSink.fromPtr(ptr).conn);
    }
};

const xcb_vtable: Sink.VTable = .{
    .map = XcbSink.mapShim,
    .configure = XcbSink.configureShim,
    .border_pixel = XcbSink.borderPixelShim,
    .park = XcbSink.parkShim,
    .stack_only = XcbSink.stackOnlyShim,
    .set_state_atom = XcbSink.setStateAtomShim,
    .flush = XcbSink.flushShim,
    .grab_server = XcbSink.grabShim,
    .ungrab_and_flush = XcbSink.ungrabAndFlushShim,
};

inline fn stackMode(s: Stack) u32 {
    return switch (s) {
        .above => xcb.XCB_STACK_MODE_ABOVE,
    };
}
