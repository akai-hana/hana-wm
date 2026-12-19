//! The slider control contract as a leaf module.
//!
//! Both the package core (`slider.zig`) and the interaction shell (`shell.zig`)
//! import this file, so the contract type never depends on the generated
//! registry. A registry with zero bound controls (both in-tree controls
//! removed) therefore still names a valid `Sub` type, and tests/future
//! consumers of the shell helpers keep compiling.
//!
//! `Write` and `CommitCost` live here with the contract because the `Sub`
//! `write`/`commit_cost` hooks name them. The scheduler (`Throttle`) lives in
//! the shell and is re-exported by the core.

const bar_config = @import("bar.config");
const drawing = @import("drawing");

/// What the caller wants a `write` to do. One hook with a named mode so the
/// clamp and the display update each live in one place.
pub const Write = enum {
    /// Display only: advance the label now, write nothing. Scroll/drag motion.
    preview,
    /// Write to the backend. The 0-100 clamp is the control's single guard.
    commit,
    /// Write and show it: a press set, or the authoritative end of a scrub.
    /// Not throttled -- dropping it would leave the backend short of the
    /// value the user is looking at.
    apply,
};

/// The latency class of ONE commit, as a value the scheduler switches on
/// rather than a bare bool. Stays a function because the class is a per-BACKEND
/// fact resolved at runtime (sysfs vs `brightnessctl`; pactl vs ALSA).
pub const CommitCost = enum { immediate, rate_limited };

/// The surface contract every slider-like control binds.
pub const Sub = struct {
    /// Config identity ("volume", "brightness", ...): the name its bar
    /// segment is selected by in `[bar.layout.*]`.
    name: []const u8,
    read_interval_ms: i64 = 5000,
    /// Runtime override of the poll cadence: a control whose cadence is a
    /// bar-config knob (volume's `volume_read_interval_ms`) supplies a hook
    /// reading the live config; null keeps the static field.
    read_interval_ms_of: ?*const fn () i64 = null,
    /// The control's 0-100 level, or null while it has no answer (renders
    /// nothing: zero-width slot, unclickable). Null HOOK = always present.
    /// Absence is in the type, so a module cannot latch a level and forget
    /// its presence flag.
    level: ?*const fn () ?u8 = null,
    /// True while the backend can write; while false interactions no-op but
    /// the level still displays.
    writable: *const fn () bool,
    /// Refresh the control's live state; returns true when the displayed
    /// state changed this call.
    read: *const fn () bool,
    /// Writes `pct`, or advances only the display -- see `Write`.
    write: *const fn (Write, u8) void,
    /// Latency class of one commit (see `CommitCost`). `immediate` commits
    /// are cheap in-process writes and never coalesced; `rate_limited` ones
    /// pass through the throttle window.
    commit_cost: *const fn () CommitCost,
    /// This control's own spawn-commit window in ms, or null to share the
    /// core default (`throttle_ms`). Ignored for `immediate` commits.
    commit_window_ms: ?i16 = null,
    /// Renders the idle label into `buf` (control-scoped scratch) from the
    /// control's own state and config, plus the label's numeric region;
    /// valid until the next call.
    label: *const fn (*const bar_config.Config, []u8) drawing.Label,
    /// Right-click action (volume's mute toggle); null = reserved no-op.
    secondary: ?*const fn () void = null,
    /// Idle width when the control has never laid out (natural-reserve
    /// fallback).
    probeNaturalWidth: u16 = 44,
};

/// A control's presence, from the contract alone. Pure, so a fake `Sub` can
/// exercise both directions without a backend -- the registry's own
/// controls are all absent in a headless test.
pub fn subPresent(sub: Sub) bool {
    if (sub.level) |l| return l() != null;
    return true;
}

/// A control's level, or null for "has not answered". Null HOOK means
/// always present, and reports 0.
pub fn subLevel(sub: Sub) ?u8 {
    const l = sub.level orelse return 0;
    return l();
}

/// The control's displayed level for the drag mapping, or 0 when it has not
/// answered (the level an empty slider would draw, so a control that loses
/// its backend mid-gesture settles at "nothing").
pub fn subLevelOrZero(sub: Sub) u8 {
    return subLevel(sub) orelse 0;
}

/// The registry-facing spelling of this contract: build.zig types the
/// generated `slider_subs` array through it, so the generated module
/// never names the concrete struct (`Sub`) or a sibling's import alias.
pub const Binding = Sub;
