//! Keybinds: resolution (keysym -> keycode against the live keyboard), the compiled dispatch map, and keyboard/mouse grabs.
const std = @import("std");

const core = @import("core");
const xcb = core.xcb;
const types = @import("types");
const masks = @import("masks");
const log = std.log.scoped(.keybinds);
const keymap = @import("keymap");
const xkb = @import("xkb");

// The (modifiers, keysym) -> Action dispatch map. Owned here, not by Config, to keep
// the pure config layer X-free (see the rationale on KeybindResolver). Rebuilt on
// startup and every config reload; the entries borrow `*const Action` pointers from
// the live config's keybindings.
var keybind_resolver: KeybindResolver = .{};
var resolved_binds: []ResolvedBind = &.{};
// Two derived views of the same config bindings, deliberately not merged into one
// array: `resolved_binds` is the KEYCODE view (config order, derived from the live XKB
// state, read by the grab path and the unresolved-keysym report) and the resolver's
// entries are the DISPATCH view (sorted by packed key, no keycode, read on every
// keypress). Merging them would make keycode resolution and dispatch building share one
// buffer and one failure path; today a failed realloc keeps the previous grabs working
// while a failed dispatch build fails closed to save one allocation. Two lists, one
// source, no fact stored twice.

pub fn buildKeybinds(keybindings: []types.Keybind) void {
    const state = xkb.getXkbState() orelse return;
    const alloc = core.getState().alloc;
    // The compiled list lives here, not in config: it is derived from the live keyboard
    // and `grabKeybindings` needs it on every regrab (even reloads that did not change
    // the bindings). One path for keyboard and binding changes.
    resolved_binds = alloc.realloc(resolved_binds, keybindings.len) catch |err| {
        // Do NOT clobber resolved_binds on failure: the old allocation is the only copy,
        // and overwriting it would leak it and silently empty the compiled list -> the
        // next keypress grabs nothing until a keymap event.
        log.warn("buildKeybinds: realloc for {} bindings failed ({}); keeping the old set", .{ keybindings.len, err });
        return;
    };
    resolveKeycodes(keybindings, state, resolved_binds);
    reportUnresolved(resolved_binds);
    keybind_resolver.rebuildDispatchMap(keybindings, alloc, core.config_rev.rev());
}

pub fn resolvedKeybinds() []const ResolvedBind {
    return resolved_binds;
}

pub fn deinitKeybinds() void {
    const alloc = core.getState().alloc;
    keybind_resolver.deinit(alloc);
    if (resolved_binds.len != 0) {
        alloc.free(resolved_binds);
        resolved_binds = &.{};
    }
}

pub fn handleMappingNotify(keyboard: bool) bool {
    if (!xkb.rebuildKeymap(keyboard)) return false;
    const cs = core.getState();

    // `buildKeybinds` is the single producer of the list, so a mapping change cannot
    // leave the grab path reading a list resolved against the old keyboard. The regrab
    // is the CALLER's step (core/loop events.zig), right after this.
    buildKeybinds(cs.config.core.keybindings.items);
    return true;
}

pub fn lookupAction(mods: masks.BindingMods, keysym: u32, live_config_rev: u32) ?*const types.Action {
    return keybind_resolver.lookup(mods, keysym, live_config_rev);
}

fn entryLessThan(_: void, a: DispatchEntry, b: DispatchEntry) bool {
    return a.key < b.key;
}

fn byKey(key: u64, e: DispatchEntry) std.math.Order {
    return std.math.order(key, e.key);
}

pub fn logShadowConflict(comptime table: []const u8, index: usize, modifiers: u16, comptime trigger_label: []const u8, trigger: u32) void {
    log.warn("{s} conflict: binding #{} (mods=0x{x:0>4} " ++
        trigger_label ++
        "=0x{x}) is shadowed; a later binding with the " ++
        "same trigger wins", .{ table, index + 1, modifiers, trigger });
}

const DispatchEntry = struct { key: u64, action: *const types.Action, binding_index: usize };

pub const KeybindResolver = struct {
    entries: std.ArrayListUnmanaged(DispatchEntry) = .empty,
    config_rev: u32 = 0,
    stale_reported: bool = false,

    inline fn dispatchKey(modifiers: u16, keysym: u32) u64 {
        return (@as(u64, modifiers) << 32) | keysym;
    }

    fn find(self: *const KeybindResolver, key: u64) ?usize {
        return std.sort.binarySearch(DispatchEntry, self.entries.items, key, byKey);
    }

    pub fn rebuildDispatchMap(self: *KeybindResolver, keybindings: []types.Keybind, allocator: std.mem.Allocator, config_rev: u32) void {
        // Recorded even when the build below fails: an empty map is still a map of THIS
        // generation, and claiming otherwise would report a mismatch the caller cannot
        // act on.
        self.config_rev = config_rev;
        self.stale_reported = false;
        self.entries.clearRetainingCapacity();
        self.entries.ensureTotalCapacity(allocator, keybindings.len) catch |e| {
            log.warn("Best-effort op failed (keybind dispatch table build): {}", .{e});
            return;
        };
        // Dedup FIRST, in config order (so each shadowed binding is reported once, where
        // the reader of the config sees it), then sort ONCE. O(n^2) over a slice of tens
        // of bindings.
        for (keybindings, 0..) |*kb, i| {
            const entry: DispatchEntry = .{ .key = dispatchKey(kb.modifiers, kb.keysym), .action = &kb.action, .binding_index = i };
            // A later binding with the same effective key wins: replacing the existing
            // entry does exactly that, and the replaced entry is the shadowed one.
            var shadowed: ?usize = null;
            for (self.entries.items, 0..) |e, j| {
                if (e.key == entry.key) {
                    shadowed = j;
                    break;
                }
            }
            if (shadowed) |idx| {
                logShadowConflict("Keybinding", self.entries.items[idx].binding_index, kb.modifiers, "keysym", kb.keysym);
                self.entries.items[idx] = entry;
                continue;
            }
            self.entries.appendAssumeCapacity(entry);
        }
        std.sort.heap(DispatchEntry, self.entries.items, {}, entryLessThan);
    }

    pub inline fn lookup(self: *const KeybindResolver, mods: masks.BindingMods, keysym: u32, live_config_rev: u32) ?*const types.Action {
        if (self.config_rev != live_config_rev) return self.reportStale(live_config_rev);
        const idx = self.find(dispatchKey(masks.toMask(mods), keysym)) orelse return null;
        return self.entries.items[idx].action;
    }

    fn reportStale(self: *const KeybindResolver, live_config_rev: u32) ?*const types.Action {
        if (!self.stale_reported) {
            // Safe through a const pointer: the resolver is module-owned and the lookup
            // is single-threaded on the event loop.
            const me: *KeybindResolver = @constCast(self);
            me.stale_reported = true;
            log.warn("Keybind dispatch table is stale (built against config rev {}, " ++
                "live is {}): keybindings are disabled for this generation. " ++
                "keybinds.buildKeybinds must run after every config load", .{ self.config_rev, live_config_rev });
        }
        return null;
    }

    pub fn deinit(self: *KeybindResolver, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
        self.entries = .empty;
    }
};

pub const ResolvedBind = struct { modifiers: u16, keysym: u32, keycode: ?u8 };

pub fn resolveKeycodes(keybindings: []const types.Keybind, state: *const xkb.XkbState, out: []ResolvedBind) void {
    // The caller sizes `out` from the binding count, so the zip is exact: a length
    // mismatch panics loudly rather than silently resolving a short list.
    for (keybindings, out) |kb, *dst| {
        dst.* = .{ .modifiers = kb.modifiers, .keysym = kb.keysym, .keycode = state.keysymToKeycode(kb.keysym) };
    }
}

pub fn reportUnresolved(resolved: []const ResolvedBind) void {
    var count: usize = 0;
    for (resolved) |r| {
        if (r.keycode != null) continue;
        if (count < 8) {
            // 64 bytes covers any XKB keysym name (longest ~20 chars).
            var name_buf: [64]u8 = undefined;
            const name = keymap.keysymGetName(r.keysym, &name_buf);
            log.warn("Keybinding mods=0x{x:0>4} keysym={s} (0x{x}) resolves to no base " ++
                "keycode and will NOT be grabbed, shifted symbols such as \"@\" " ++
                "must be bound via their unshifted key name (e.g. \"2\")", .{ r.modifiers, name, r.keysym });
        }
        count += 1;
    }
    if (count > 8) log.warn("... and {} further unresolvable keybindings", .{count - 8});
}

const max_keybind_cookies = 1024;

const CookieEntry = struct { cookie: xcb.xcb_void_cookie_t, keycode: u8 };

const cap_detail: usize = 4;

const FailureReporter = struct {
    failed: usize = 0,

    fn detail(self: *FailureReporter) bool {
        self.failed += 1;
        return self.failed <= cap_detail;
    }

    fn tail(self: *const FailureReporter, comptime what: []const u8) void {
        if (self.failed > cap_detail)
            log.warn("{} further {s} failed", .{ self.failed - cap_detail, what });
    }
};

fn fillGrabCookies(cookies: []CookieEntry, resolved: []const ResolvedBind) usize {
    var n: usize = 0;
    const cs = core.getState();
    // The caller's compiled list, not cs.config.keybindings: keycodes are derived from
    // the live keyboard and deliberately not stored in config.
    for (resolved) |kb| {
        const keycode = kb.keycode orelse continue;

        // Check once per keybinding that the full lock-modifier set fits: avoids a
        // per-lock branch and prevents partial grabs when the buffer is nearly full.
        if (n + masks.lock_modifiers.len > cookies.len) {
            log.warn("Too many keybindings. Increase max_keybind_cookies (currently {})", .{max_keybind_cookies});
            break;
        }

        for (masks.lock_modifiers) |lock| {
            cookies[n] = .{ .cookie = xcb.xcb_grab_key_checked(cs.conn, 0, cs.root, @intCast(kb.modifiers | lock), keycode, xcb.XCB_GRAB_MODE_ASYNC, xcb.XCB_GRAB_MODE_ASYNC), .keycode = keycode };
            n += 1;
        }
    }
    return n;
}

fn checkGrabCookies(cookies: []const CookieEntry) void {
    const conn = core.getState().conn;
    var reporter: FailureReporter = .{};
    for (cookies) |entry| {
        if (xcb.xcb_request_check(conn, entry.cookie)) |err| {
            std.c.free(err);
            if (reporter.detail()) log.warn("Failed to grab keycode: {}", .{entry.keycode});
        }
    }
    reporter.tail("keybind grab");
}

pub const MouseGrabSpec = struct { buttons: []const u8, modifiers: u16, lock_bits: u16 };

pub const mouse_grab_buttons = [_]u8{ masks.mouse_button_left, masks.mouse_button_middle, masks.mouse_button_right, masks.mouse_button_scroll_up, masks.mouse_button_scroll_down };

pub fn undeliverableMouseBindReason(mb: types.MouseBind, grab: MouseGrabSpec) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, grab.buttons, mb.button) == null) return "the root grab covers Button1-5 only";
    if ((mb.modifiers & ~grab.lock_bits & ~grab.modifiers) != 0)
        return "the root grab is taken with Super+Button only, with no other modifier";
    if ((mb.modifiers & grab.modifiers) == 0)
        return "the root grab is taken with Super held";
    return null;
}

const MouseGrabLabel = struct { button: u8, lock: u16 };

const MouseGrab = struct { cookie: xcb.xcb_void_cookie_t, label: MouseGrabLabel };

pub fn grabMouseButtons() void {
    const cs = core.getState();
    var grabs: [mouse_grab_buttons.len * masks.lock_modifiers.len]MouseGrab = undefined;
    var n: usize = 0;
    for (mouse_grab_buttons) |button| {
        for (masks.lock_modifiers) |lock| {
            grabs[n] = .{ .cookie = xcb.xcb_grab_button(cs.conn, 0, cs.root, xcb.XCB_EVENT_MASK_BUTTON_PRESS |
                xcb.XCB_EVENT_MASK_BUTTON_RELEASE |
                xcb.XCB_EVENT_MASK_POINTER_MOTION, xcb.XCB_GRAB_MODE_SYNC, xcb.XCB_GRAB_MODE_SYNC, cs.root, xcb.XCB_NONE, button, @intCast(masks.mod_super | lock)), .label = .{ .button = button, .lock = lock } };
            n += 1;
        }
    }
    // Fire every cookie before reading any reply -- same round-trip discipline as the
    // key grabs.
    var reporter: FailureReporter = .{};
    for (grabs[0..n]) |grab| {
        if (xcb.xcb_request_check(cs.conn, grab.cookie)) |err| {
            std.c.free(err);
            if (reporter.detail()) log.warn("Failed to grab Super+Button{d}{s} on the root window; " ++
                "another client is holding it, so that mouse binding will not fire", .{ grab.label.button, if (grab.label.lock == 0) "" else " (with a lock modifier held)" });
        }
    }
    reporter.tail("mouse grab");
    _ = xcb.xcb_flush(cs.conn);
}

pub fn grabKeybindings(resolved: []const ResolvedBind) void {
    const cs = core.getState();
    _ = xcb.xcb_ungrab_key(cs.conn, xcb.XCB_GRAB_ANY, cs.root, xcb.XCB_MOD_MASK_ANY);

    var cookies: [max_keybind_cookies]CookieEntry = undefined;
    const n = fillGrabCookies(&cookies, resolved);

    checkGrabCookies(cookies[0..n]);

    _ = xcb.xcb_flush(cs.conn);
}
