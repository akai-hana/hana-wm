//! Headless tests for `core/input/xkb`'s pure surface (P1-28): the
//! keycode<->keysym lookups over a table built here rather than from a live
//! server, and the rebuild guards that must hold before any X traffic
//! exists. The live-server half (initXkb's retry ladder, the extension
//! negotiation) needs a display and stays with the e2e boot scenarios.

const std = @import("std");
const testing = std.testing;
const xkb = @import("xkb");
const keymap = @import("keymap");
const masks = @import("masks");

const NoSymbol = keymap.XKB_KEY_NoSymbol;

const Pair = struct { kc: u8, sym: u32 };

const test_keymap =
    \\xkb_keymap {
    \\  xkb_keycodes { include "evdev+aliases(qwerty)" };
    \\  xkb_types { include "complete" };
    \\  xkb_compatibility { include "complete" };
    \\  xkb_symbols {
    \\    include "pc+us(altgr-intl)+ru:2+inet(evdev)"
    \\    key <FK01> { [ ISO_Next_Group ] };
    \\  };
    \\};
;

/// An XkbState over a synthetic table, with a real libxkbcommon context,
/// keymap, and key state (headless: libxkbcommon needs no X server). The flat
/// table/reverse pair is built the same way `XkbState.init` builds it, so the
/// lookups below exercise the production wiring rather than a re-implementation.
fn stateOf(pairs: []const Pair) !xkb.XkbState {
    var table: [keymap.x11_max_keycode]u32 = @splat(NoSymbol);
    for (pairs) |p| table[p.kc] = p.sym;
    const ctx = keymap.xkb.xkb_context_new(keymap.xkb.XKB_CONTEXT_NO_FLAGS) orelse
        return error.XkbContextFailed;
    errdefer keymap.xkb.xkb_context_unref(ctx);
    const km = keymap.xkb.xkb_keymap_new_from_string(
        ctx,
        test_keymap,
        keymap.xkb.XKB_KEYMAP_FORMAT_TEXT_V1,
        keymap.xkb.XKB_KEYMAP_COMPILE_NO_FLAGS,
    ) orelse return error.XkbKeymapFailed;
    errdefer keymap.xkb.xkb_keymap_unref(km);
    const keystate = keymap.xkb.xkb_state_new(km) orelse return error.XkbStateFailed;
    return .{
        .context = ctx,
        .km = km,
        .keystate = keystate,
        .keysym_by_keycode = table,
        .reverse = keymap.buildReverseIndex(table),
    };
}

test "xkb: keycodeToKeysym / keysymToKeycode round-trip a synthetic table" {
    var st = try stateOf(&.{
        .{ .kc = 24, .sym = 0x0071 }, // q
        .{ .kc = 25, .sym = 0x0077 }, // w
        .{ .kc = 38, .sym = 0x0061 }, // a
    });
    defer st.deinit();

    // The flat table is indexed by RAW keycode; unmapped keycodes read
    // NoSymbol, never a neighbour's symbol.
    try testing.expectEqual(@as(u32, 0x0071), st.keycodeToKeysym(24));
    try testing.expectEqual(@as(u32, 0x0061), st.keycodeToKeysym(38));
    try testing.expectEqual(@as(u32, NoSymbol), st.keycodeToKeysym(0));
    try testing.expectEqual(@as(u32, NoSymbol), st.keycodeToKeysym(100));

    // The reverse lookup is the one config parsing and the live grab path
    // both resolve through; an absent keysym is null, not a near miss.
    try testing.expectEqual(@as(u8, 24), st.keysymToKeycode(0x0071).?);
    try testing.expectEqual(@as(u8, 38), st.keysymToKeycode(0x0061).?);
    try testing.expectEqual(@as(?u8, null), st.keysymToKeycode(0x0078));
    try testing.expectEqual(@as(?u8, null), st.keysymToKeycode(NoSymbol));
}

test "xkb: rebuildKeymap never rebuilds for modifier-map/pointer remaps" {
    // The MappingNotify half-contract: only MappingKeyboard events rebuild.
    // `false` must bail before any state or connection touch -- xmodmap
    // routinely emits the other two kinds, and rebuilding for them would
    // storm the grab path over a change that cannot have affected a binding.
    try testing.expect(!xkb.rebuildKeymap(false));
}

test "xkb: rebuildKeymap(true) fails closed before initXkb" {
    // Fresh test binary: the module-owned state is null. The mapping-change
    // path must return false rather than unwrap it, so a MappingNotify
    // arriving in the boot window is a no-op instead of a crash.
    try testing.expect(!xkb.rebuildKeymap(true));
}

test "xkb: keysymForEvent resolves shift, caps lock, and AltGr levels" {
    var st = try stateOf(&.{});
    defer st.deinit();

    // Raw X keycode 38 is <AC01>; resolution must not offset it.
    try testing.expectEqual(@as(u32, 0x0061), st.keysymForEvent(38, 0)); // a
    try testing.expectEqual(@as(u32, 0x0041), st.keysymForEvent(38, masks.mod_shift)); // A
    try testing.expectEqual(@as(u32, 0x0041), st.keysymForEvent(38, masks.mod_capslock)); // A
    // Shift cancels Caps Lock.
    try testing.expectEqual(@as(u32, 0x0061), st.keysymForEvent(38, masks.mod_capslock | masks.mod_shift));
    // Mod5 (AltGr) selects the third level: aacute.
    try testing.expectEqual(@as(u32, 0x00e1), st.keysymForEvent(38, 0x0080));
}

test "xkb: layout group toggles track presses and resolve group 2 keysyms" {
    var st = try stateOf(&.{});
    defer st.deinit();

    try testing.expectEqual(@as(u32, 0x0061), st.keysymForEvent(38, 0));
    st.noteKeyDown(67); // <FK01> = ISO_Next_Group
    st.noteKeyUp(67);
    const group2 = st.keysymForEvent(38, 0);
    try testing.expect(group2 != 0x0061);
    try testing.expect(group2 != NoSymbol);
    st.noteKeyDown(67);
    st.noteKeyUp(67);
    try testing.expectEqual(@as(u32, 0x0061), st.keysymForEvent(38, 0));
}
