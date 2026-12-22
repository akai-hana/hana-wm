//! XKB keyboard state: the live keycode->keysym table, its construction from the keymap, and mapped-key tracking.
const std = @import("std");

const core = @import("core");

const log = std.log.scoped(.xkb);

const keymap = @import("keymap");
const masks = @import("masks");
const xkb = keymap.xkb;

const xkb_context = keymap.xkb_context;
const XkbKeymap = xkb.struct_xkb_keymap;
const XkbKeyState = xkb.struct_xkb_state;

var xkb_state: ?XkbState = null;

pub fn initXkb(conn: core.Connection) !void {
    xkb_state = try XkbState.init(conn);
}

pub fn deinitXkb() void {
    if (xkb_state) |*s| s.deinit();
    xkb_state = null;
}

pub fn getXkbState() ?*const XkbState {
    return if (xkb_state) |*s| s else null;
}

fn getXkbStateMut() ?*XkbState {
    return if (xkb_state) |*s| s else null;
}

pub fn rebuildKeymap(keyboard: bool) bool {
    if (!keyboard) return false;
    const state = getXkbStateMut() orelse return false;
    state.rebuild(core.getState().conn);
    return true;
}

const max_xkb_retries: u8 = 3;

const xkb_retry_delay_ms: u64 = 20;

const xkb_detectable_auto_repeat_mask: u32 = 1; // XkbPCF_DetectableAutoRepeatMask

fn enableDetectableAutoRepeat(conn: core.Connection) void {
    const c = core.xcb;

    const xconn: ?*c.struct_xcb_connection_t = conn;
    const ext = c.xcb_get_extension_data(xconn, &c.xcb_xkb_id) orelse {
        log.warn("XKB: extension data unavailable; detectable auto-repeat not enabled", .{});
        return;
    };
    if (ext.*.present == 0) {
        log.warn("XKB: extension not present; detectable auto-repeat not enabled", .{});
        return;
    }

    // XkbUseCoreKbd = 0x0100 selects the core keyboard device.
    const xkb_use_core_kbd: c.xcb_xkb_device_spec_t = 0x0100;
    const cookie = c.xcb_xkb_per_client_flags(
        xconn,
        xkb_use_core_kbd,
        xkb_detectable_auto_repeat_mask, // change
        xkb_detectable_auto_repeat_mask, // value: enable
        0, // ctrlsToChange
        0, // autoCtrls
        0, // autoCtrlsValues
    );
    if (c.xcb_xkb_per_client_flags_reply(xconn, cookie, null)) |reply| {
        defer std.c.free(reply);
        if (reply.*.supported & xkb_detectable_auto_repeat_mask != 0) {
            log.info("XKB: detectable auto-repeat enabled", .{});
        } else {
            log.warn("XKB: server does not support detectable auto-repeat", .{});
        }
    } else {
        log.warn("XKB: failed to enable detectable auto-repeat", .{});
    }
}

pub const XkbState = struct {
    context: *xkb_context,
    km: *XkbKeymap,
    keystate: *XkbKeyState,
    keysym_by_keycode: [keymap.x11_max_keycode]u32,
    reverse: keymap.ReverseIndex,

    pub fn init(xcb_conn: core.Connection) !XkbState {
        const ctx = xkb.xkb_context_new(xkb.XKB_CONTEXT_NO_FLAGS) orelse
            return error.XkbContextFailed;
        errdefer xkb.xkb_context_unref(ctx);

        try withRetries(void, xcb_conn, setupOnce, error.XkbSetupFailed);

        // After the extension is negotiated; see `xkb_detectable_auto_repeat_mask` for
        // why correct held-key repeat handling requires this.
        enableDetectableAutoRepeat(xcb_conn);

        const device_id = try withRetries(i32, xcb_conn, deviceOnce, error.XkbNoKeyboard);

        const built = try withRetries(BuiltKeymap, keymapOnceArgs{ .ctx = ctx, .conn = xcb_conn, .device_id = device_id }, keymapOnce, error.XkbKeymapFailed);
        errdefer xkb.xkb_keymap_unref(built.km);
        const keystate = xkb.xkb_state_new(built.km) orelse return error.XkbStateFailed;
        return XkbState{ .context = ctx, .km = built.km, .keystate = keystate, .keysym_by_keycode = built.table, .reverse = built.reverse };
    }

    pub fn deinit(self: *XkbState) void {
        xkb.xkb_state_unref(self.keystate);
        xkb.xkb_keymap_unref(self.km);
        xkb.xkb_context_unref(self.context);
    }

    pub fn rebuild(self: *XkbState, xcb_conn: core.Connection) void {
        const device_id = xkb.xkb_x11_get_core_keyboard_device_id(@ptrCast(xcb_conn));
        if (device_id == -1) {
            // The core keyboard can be absent (headless/virtual X server). Returning
            // silently would make that indistinguishable from a device with nothing to
            // rebuild -- the failure that reads as "my keybinds stopped working after
            // xmodmap".
            log.warn("XKB: no core keyboard device id; keymap not rebuilt after mapping change", .{});
            return;
        }
        // Build the replacement fully before swapping: a failed rebuild leaves
        // dispatch and text entry fully functional on the old mapping.
        const built = keymapOnce(keymapOnceArgs{ .ctx = self.context, .conn = xcb_conn, .device_id = device_id }) orelse {
            log.warn("XKB: keymap rebuild failed after mapping change; keeping old mapping", .{});
            return;
        };
        const keystate = xkb.xkb_state_new(built.km) orelse {
            xkb.xkb_keymap_unref(built.km);
            log.warn("XKB: keymap state creation failed after mapping change; keeping old mapping", .{});
            return;
        };
        const old_state = self.keystate;
        const old_km = self.km;
        self.keystate = keystate;
        self.km = built.km;
        self.keysym_by_keycode = built.table;
        self.reverse = built.reverse;
        xkb.xkb_state_unref(old_state);
        xkb.xkb_keymap_unref(old_km);
    }

    pub inline fn keycodeToKeysym(self: *const XkbState, keycode: u8) u32 {
        return self.keysym_by_keycode[keycode];
    }

    pub fn keysymForEvent(self: *const XkbState, keycode: u8, core_mods: u16) u32 {
        const depressed: u32 = core_mods & ~masks.lock_bits;
        const locked: u32 = core_mods & masks.lock_bits;
        const layout = xkb.xkb_state_serialize_layout(self.keystate, xkb.XKB_STATE_LAYOUT_EFFECTIVE);
        _ = xkb.xkb_state_update_mask(self.keystate, depressed, 0, locked, 0, 0, layout);
        const key = @as(u32, keycode);
        const sym = xkb.xkb_state_key_get_one_sym(self.keystate, key);
        if (sym == keymap.XKB_KEY_NoSymbol) return self.keycodeToKeysym(keycode);
        return sym;
    }

    pub fn noteKeyDown(self: *const XkbState, keycode: u8) void {
        _ = xkb.xkb_state_update_key(self.keystate, @as(u32, keycode), xkb.XKB_KEY_DOWN);
    }

    pub fn noteKeyUp(self: *const XkbState, keycode: u8) void {
        _ = xkb.xkb_state_update_key(self.keystate, @as(u32, keycode), xkb.XKB_KEY_UP);
    }

    pub inline fn keysymToKeycode(self: *const XkbState, keysym: u32) ?u8 {
        return self.reverse.find(keysym);
    }
};

fn withRetries(comptime T: type, args: anytype, comptime attempt: fn (@TypeOf(args)) ?T, comptime failure: anytype) !T {
    for (0..max_xkb_retries) |i| {
        if (attempt(args)) |result| return result;
        if (i + 1 < max_xkb_retries) core.sleepMs(xkb_retry_delay_ms);
    }
    return failure;
}

fn setupOnce(conn: core.Connection) ?void {
    const ok = xkb.xkb_x11_setup_xkb_extension(@ptrCast(conn), xkb.XKB_X11_MIN_MAJOR_XKB_VERSION, xkb.XKB_X11_MIN_MINOR_XKB_VERSION, xkb.XKB_X11_SETUP_XKB_EXTENSION_NO_FLAGS, null, null, null, null);
    return if (ok == 0) null else {};
}

fn deviceOnce(conn: core.Connection) ?i32 {
    const device_id = xkb.xkb_x11_get_core_keyboard_device_id(@ptrCast(conn));
    return if (device_id == -1) null else device_id;
}

const keymapOnceArgs = struct { ctx: *xkb_context, conn: core.Connection, device_id: i32 };

const BuiltKeymap = struct { km: *XkbKeymap, table: [keymap.x11_max_keycode]u32, reverse: keymap.ReverseIndex };

fn keymapOnce(args: keymapOnceArgs) ?BuiltKeymap {
    const km = xkb.xkb_x11_keymap_new_from_device(args.ctx, @ptrCast(args.conn), args.device_id, xkb.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return null;
    const built = keymap.buildKeysymTable(km);
    if (!built.healthy) {
        xkb.xkb_keymap_unref(km);
        return null;
    }
    return .{ .km = km, .table = built.table, .reverse = keymap.buildReverseIndex(built.table) };
}
