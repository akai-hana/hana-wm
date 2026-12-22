//! Input-layer protocol vocabulary: modifier masks, event masks, mouse button codes, and keysym helpers.

// Modifier masks (X protocol: Shift=1<<0, Lock=1<<1, Control=1<<2, Mod1..Mod5=1<<3..1<<7).
// u16 as the XCB API's modifier fields require.
pub const mod_shift: u16 = 1 << 0;
pub const mod_capslock: u16 = 1 << 1;
pub const mod_control: u16 = 1 << 2;
pub const mod_alt: u16 = 1 << 3;
pub const mod_numlock: u16 = 1 << 4;
pub const mod_scrolllock: u16 = 1 << 5;
pub const mod_super: u16 = 1 << 6;

// Mouse button codes (X11 button numbering)
pub const mouse_button_left: u8 = 1;
pub const mouse_button_middle: u8 = 2;
pub const mouse_button_right: u8 = 3;
pub const mouse_button_scroll_up: u8 = 4;
pub const mouse_button_scroll_down: u8 = 5;

// Modifier keysym band. X11 reserves XK_Shift_L..XK_Hyper_R (0xFFE1..0xFFEE) for
// modifier keys; the check widens it by one key on each side (neither a valid
// editing/navigation key) so bare modifier presses drop without log noise. Shared by
// core/input/keys.zig and the prompt.
pub const modifier_keysym_lo: u32 = 0xFFE0;
pub const modifier_keysym_hi: u32 = 0xFFEF;

pub inline fn isModifierKeysym(keysym: u32) bool {
    return keysym >= modifier_keysym_lo and keysym <= modifier_keysym_hi;
}

pub const lock_bits: u16 = mod_capslock | mod_numlock | mod_scrolllock;

pub const lock_modifiers: [8]u16 = .{ 0, mod_capslock, mod_numlock, mod_scrolllock, mod_capslock | mod_numlock, mod_capslock | mod_scrolllock, mod_numlock | mod_scrolllock, mod_capslock | mod_numlock | mod_scrolllock };

pub const core_event_code_mask: u8 = 0x7f;

pub inline fn coreEventType(response_type: u8) u8 {
    return response_type & core_event_code_mask;
}

pub const EventMasks = struct {
    // DWM verbatim (setup() in dwm.c): SubstructureRedirect|Notify, ButtonPress,
    // PointerMotion, Enter/LeaveWindow, StructureNotify, PropertyChange -- except for
    // these deliberate deviations, all because this WM differs:
    //  - KEY_PRESS: our keybind grabs land on root via xcb_grab_key.
    //  - POINTER_MOTION (raw): volume bounded by motion coalescing in
    //    events.handleXcbEvents (collapses a run to its last event per poll wakeup).
    //  - BUTTON_RELEASE: DWM's drags run their own blocking XGrabPointer loop so root
    //    never needs it; ours are async, with the Super+Button grab engaged for the
    //    whole gesture. Without this bit drag.active sticks true and hover-focus drops
    //    every EnterNotify until the WM restarts.
    //  - KEY_RELEASE: the release half of every binding press, and the way a passive
    //    grab's held key keeps re-firing under detectable auto-repeat (the root mask,
    //    not the grab, decides what the WM receives).
    pub const root_window: u32 = 1 << 20 | // SubstructureRedirect
        1 << 19 | // SubstructureNotify
        1 << 0 | // KeyPress
        1 << 1 | // KeyRelease
        1 << 2 | // ButtonPress
        1 << 3 | // ButtonRelease
        1 << 6 | // PointerMotion
        1 << 4 | // EnterWindow
        1 << 5 | // LeaveWindow
        1 << 17 | // StructureNotify (DWM: StructureNotifyMask)
        1 << 22; // PropertyChange

    // DWM verbatim (manage() in dwm.c): EnterWindow|FocusChange|PropertyChange|
    // StructureNotify via XSelectInput; buttons via XGrabButton (grabbuttons).
    // Deliberately NO BUTTON_PRESS: unfocused-window buttons arrive via grabbuttons'
    // grabs and focused ones via the focus-specific grabs. Adding it here would
    // duplicate them and interfere with SYNC-mode grab sequencing.
    pub const managed_window: u32 = 1 << 4 | // EnterWindow (DWM: EnterWindowMask)
        1 << 21 | // FocusChange (DWM: FocusChangeMask)
        1 << 22 | // PropertyChange (DWM: PropertyChangeMask)
        1 << 17; // StructureNotify (DWM: StructureNotifyMask)
};

pub const BindingMods = packed struct(u4) {
    shift: bool = false,
    control: bool = false,
    alt: bool = false,
    super: bool = false,

    pub inline fn isEmpty(m: BindingMods) bool {
        return @as(u4, @bitCast(m)) == 0;
    }
};

pub inline fn normalizeModifiers(state: u16) BindingMods {
    return .{ .shift = state & mod_shift != 0, .control = state & mod_control != 0, .alt = state & mod_alt != 0, .super = state & mod_super != 0 };
}

pub inline fn toMask(m: BindingMods) u16 {
    var mask: u16 = 0;
    if (m.shift) mask |= mod_shift;
    if (m.control) mask |= mod_control;
    if (m.alt) mask |= mod_alt;
    if (m.super) mask |= mod_super;
    return mask;
}
