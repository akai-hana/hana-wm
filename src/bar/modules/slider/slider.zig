//! Slider package core: the `Sub` control contract, the shared pct/geometry
//! maps, the ordered backend ladder, and one bar segment per discovered
//! control.
//!
//! A sibling that declares `pub const sub: Sub` becomes its own segment
//! ("volume", "brightness", ...) through the generated `bar.slider_subs`
//! registry, so controls are selected, ordered and spaced independently in
//! `[bar.layout.*]`. Siblings without the binding are private helpers.
//! Interaction, polling and commit scheduling live in `shell.zig`; this file
//! never names a control.

const std = @import("std");
const bar_config = @import("bar.config");
const contract = @import("bar.contract");
const drawing = @import("drawing");
const shell = @import("shell");

/// Generated registry: one entry per sibling declaring `pub const sub`.
pub const subs = @import("bar.slider_subs").subs;

/// What the caller wants a `write` to do.
pub const Write = enum {
    /// Display only; write nothing. Scroll/drag motion.
    preview,
    /// Write to the backend. The 0-100 clamp is the control's single guard.
    commit,
    /// Write and show it: a press set, or the authoritative end of a scrub.
    /// Never throttled -- dropping it would leave the backend short of the
    /// value the user is looking at.
    apply,
};

/// Latency class of one commit, resolved per backend at runtime (sysfs vs
/// spawned command; pactl vs ALSA ioctl).
pub const CommitCost = enum { immediate, rate_limited };

/// The surface contract every slider-like control binds.
pub const Sub = struct {
    /// Config identity ("volume", "brightness", ...): also the segment name
    /// selected in `[bar.layout.*]`.
    name: []const u8,
    read_interval_ms: i64 = 5000,
    /// Runtime override of the poll cadence: a control whose cadence is a
    /// bar-config knob (volume's `volume_read_interval_ms`) supplies a hook
    /// reading the live config; null keeps the static field.
    read_interval_ms_of: ?*const fn () i64 = null,
    /// The control's 0-100 level, or null while it has no answer (renders
    /// nothing, unclickable). Null HOOK = always present. Absence is in the
    /// type, so a module cannot latch a level and forget its presence flag.
    level: ?*const fn () ?u8 = null,
    /// True while the backend can write; while false interactions no-op but
    /// the level still displays.
    writable: *const fn () bool,
    /// Refresh the control's live state; true when the displayed state
    /// changed this call.
    read: *const fn () bool,
    /// Writes `pct`, or advances only the display -- see `Write`.
    write: *const fn (Write, u8) void,
    /// Latency class of one commit (see `CommitCost`).
    commit_cost: *const fn () CommitCost,
    /// This control's own spawn-commit window in ms, or null to share the
    /// shell default (`throttle_ms`). Ignored for `immediate` commits.
    commit_window_ms: ?i16 = null,
    /// Renders the idle label into `buf` (control-scoped scratch) from the
    /// control's own state and config, plus the label's numeric region;
    /// valid until the next call.
    label: *const fn (*const bar_config.Config, []u8) drawing.Label,
    /// Right-click action (volume's mute toggle); null = reserved no-op.
    secondary: ?*const fn () void = null,
    /// Idle width when the control has never laid out.
    probeNaturalWidth: u16 = 44,
};

/// The registry-facing spelling of this contract; the generated
/// `slider_subs` array is typed through it.
pub const Binding = Sub;

/// Presence from the contract alone: a null level hook is always present.
pub fn subPresent(sub: Sub) bool {
    if (sub.level) |l| return l() != null;
    return true;
}

/// The control's level, or null for "has not answered". A null HOOK means
/// always present and reports 0.
pub fn subLevel(sub: Sub) ?u8 {
    const l = sub.level orelse return 0;
    return l();
}

/// The displayed level for the drag mapping, or 0 when it has not answered.
pub fn subLevelOrZero(sub: Sub) u8 {
    return subLevel(sub) orelse 0;
}

/// The single pct<->range map shared by every backend: nearest rounding in
/// both directions. Not lossless at odd spans: 50 % of 0..87 writes raw 44,
/// which reads back as 51 %, so callers must not assume a written percent
/// round-trips exactly. A degenerate (zero-length or inverted) range maps the
/// range floor on write and 0 on read.
pub fn rawFromPct(comptime T: type, pct: u8, min: T, max: T) T {
    if (max <= min) return min;
    const span: i128 = @as(i128, max) - @as(i128, min);
    const lead: i128 = @min(@divTrunc(@as(i128, clampPct(pct)) * span + 50, 100), span);
    return @intCast(@as(i128, min) + lead);
}

/// The one clamp every level passes: 0-100 % is all the backend ever
/// receives. Every commit/write mode MUST go through this function.
pub fn clampPct(v: u8) u8 {
    return @min(v, 100);
}

/// Inverse of `rawFromPct`: raw value onto the 0-100 scale.
pub fn pctFromRaw(comptime T: type, raw: T, min: T, max: T) u8 {
    if (max <= min) return 0;
    const span: i128 = @as(i128, max) - @as(i128, min);
    const off: i128 = std.math.clamp(@as(i128, raw) - @as(i128, min), 0, span);
    const pct: i128 = @divTrunc(off * 100 + @divTrunc(span, 2), span);
    return @intCast(@min(pct, 100));
}

/// Levels are 0-100 %, i.e. 0-200 half-percent units.
pub const max_half_pct: u16 = 200;
/// One wheel detent: 2.5 %, in half-percent units.
pub const detent_half_pct: u16 = 5;

/// The next 2.5 % detent strictly above (`dir > 0`) or below (`dir <= 0`)
/// `half`, saturating at 0/100 %. Callers that speak whole percent display
/// `target / 2`; the fraction lets a later wheel step continue from the
/// detent instead of truncating it again.
pub fn snapHalf(half: u16, dir: i8) u16 {
    const h = @min(half, max_half_pct);
    if (dir > 0) {
        const next = (h / detent_half_pct + 1) * detent_half_pct;
        return @min(next, max_half_pct);
    }
    if (h == 0) return 0;
    return ((h - 1) / detent_half_pct) * detent_half_pct;
}

/// Like `snapHalf`, but skips detents whose whole-percent truncation equals
/// `shown`: a wheel tick must move the label, and 72.5 % displays as 72 %.
/// The 0/100 % ends are real boundaries, not invisible detents.
pub fn snapHalfVisible(half: u16, dir: i8, shown: u8) u16 {
    var target = snapHalf(half, dir);
    while (target / 2 == @as(u16, shown) and target != 0 and target != max_half_pct)
        target = snapHalf(target, dir);
    return target;
}

/// Maps a pointer offset to 0-100 % of the slot spanning `slot_w` pixels
/// [slot_x, slot_x + slot_w). Both ends are inclusive for pointer pixels:
/// the last clickable pixel (`slot_x + slot_w - 1`) maps to 100 %, matching
/// the hit-test's accepted range `offset < bound`. Offsets past the far edge
/// saturate at 100 %. The span is clamped to 1, so a slot with no painted
/// width yet (or 1px wide) still maps instead of trapping or wrapping.
pub fn pctFromSlot(slot_x: u16, slot_w: u16, offset: u16) u8 {
    const base: u32 = @as(u32, offset) -| @as(u32, slot_x);
    const span: u32 = if (slot_w > 1) @as(u32, slot_w - 1) else 1;
    const clamped: u32 = @min(base, span);
    const v: u32 = clamped * 100 / span;
    return @intCast(@min(v, 100));
}

/// The fill-boundary map: the pixel offset within a slot where a 0-100 level
/// ends. Rounds rather than truncating, so the midpoint of a slot is 50 % and
/// a 50 % fill lines up with the pointer that set it. This is a boundary in
/// [slot_x, slot_x + slot_w], not a clickable pixel index: a 100 % fill ends
/// at the slot's right edge, one past its last pixel. Clamps the u32 -> u16
/// narrowing (two u16 arguments can sum past u16).
pub fn offsetFromPct(slot_x: u16, slot_w: u16, pct: u8) u16 {
    const x: u32 = slot_x;
    const clamped: u32 = @min(pct, 100);
    const at = x + (@as(u32, slot_w) * clamped + 50) / 100;
    return @intCast(@min(at, @as(u32, std.math.maxInt(u16))));
}

/// Ordered backend ladder. A control declares its backends in priority order
/// and binds each to `read`, `write` and an optional `secondary` action. The
/// ladder latches ONE backend and routes every direction through it, so reads
/// and writes can never disagree about which path is live. A failed operation
/// drops the latch and walks the remaining backends in order. A read-only
/// backend (sysfs after a denied write) is used for display only when no
/// writable backend answers. Total failure is negative-cached for `retry_ms`
/// after `tolerance` consecutive misses; `early` may request a walk sooner.
pub fn Ladder(comptime Reading: type) type {
    return struct {
        const Self = @This();

        pub const Backend = struct {
            /// Current reading, or null when this backend cannot answer.
            read: *const fn () ?Reading,
            /// Applies `value`; false on any failure so the ladder falls
            /// through to the next backend.
            write: *const fn (Reading) bool,
            /// Optional right-click/action operation (volume mute toggle).
            secondary: ?*const fn (Reading) bool = null,
            /// Optional capability override: false marks a display-only
            /// backend until its state is reset.
            writable: ?*const fn () bool = null,
            /// True when a commit is an in-process write (no subprocess).
            immediate: bool = false,
        };

        /// Backends in priority order. This is the control's fixed table.
        backends: []const Backend,
        /// The one latched backend; null until a read finds a path.
        active: ?*const Backend = null,
        failures: u8 = 0,
        failed_at_ms: i64 = 0,
        retry_at_ms: i64 = 0,
        /// Base cooldown after the ladder has exhausted its tolerance.
        retry_ms: i64,
        /// Consecutive total failures before the cooldown arms.
        tolerance: u8 = 1,
        /// Optional early-walk decision: (now, failed_at, retry_at) -> walk.
        early: ?*const fn (now: i64, failed_at_ms: i64, retry_at_ms: i64) bool = null,

        /// Clears the resolved path and backoff. Used on config/device change.
        pub fn reset(self: *Self) void {
            self.active = null;
            self.noteSuccess();
        }

        /// Latches a backend directly (test seam / explicit selection).
        pub fn latch(self: *Self, backend: *const Backend) void {
            self.active = backend;
            self.noteSuccess();
        }

        /// True while the active backend can accept writes.
        pub fn writable(self: *const Self) bool {
            const backend = self.active orelse return false;
            return isWritable(backend);
        }

        /// True when the active backend's commits are in-process.
        pub fn isImmediate(self: *const Self) bool {
            const backend = self.active orelse return false;
            return isWritable(backend) and backend.immediate;
        }

        /// Refreshes through the latched backend, or walks the ladder when
        /// none is latched (or the latched one just failed). Null while no
        /// backend answers and the ladder is inside its cooldown.
        pub fn read(self: *Self, now: i64) ?Reading {
            if (self.active) |backend| {
                if (backend.read()) |reading| {
                    if (isWritable(backend)) {
                        self.noteSuccess();
                        return reading;
                    }
                    // A display-only latch stays useful, but it must not hide
                    // a writable backend that recovered: retry the ladder on
                    // the same schedule that gives up on a dead module.
                    if (!self.canWalk(now)) return reading;
                    return self.walkRead(now, backend) orelse reading;
                }
                self.active = null;
                return self.walkRead(now, backend);
            }
            if (!self.canWalk(now)) return null;
            return self.walkRead(now, null);
        }

        /// Writes through the latched backend. On failure (or a read-only
        /// latch) the latch drops and the remaining backends are tried in
        /// priority order: each must be writable, answer a read, and accept
        /// the write before it is latched.
        pub fn write(self: *Self, value: Reading) bool {
            const failed = self.active orelse return false;
            if (isWritable(failed) and failed.write(value)) {
                self.noteSuccess();
                return true;
            }
            self.active = null;
            return self.walkWrite(failed, value);
        }

        /// Runs the secondary action through the latched backend, with the
        /// same fallback walk as `write`. A fallback receives the fresh
        /// reading of the backend it is about to act on, never the stale
        /// reading of the backend that just failed.
        pub fn secondary(self: *Self, value: Reading) bool {
            const failed = self.active orelse return false;
            if (isWritable(failed)) {
                // A writable backend without a secondary action is simply
                // inapplicable; keep its latch instead of walking.
                const action = failed.secondary orelse return false;
                if (action(value)) {
                    self.noteSuccess();
                    return true;
                }
            }
            self.active = null;
            return self.walkSecondary(failed);
        }

        fn isWritable(backend: *const Backend) bool {
            if (backend.writable) |pred| return pred();
            return true;
        }

        fn walkRead(self: *Self, now: i64, skip: ?*const Backend) ?Reading {
            var read_only: ?*const Backend = null;
            var read_only_value: ?Reading = null;
            for (self.backends) |*backend| {
                if (skip) |s| if (s == backend) continue;
                const reading = backend.read() orelse continue;
                if (!isWritable(backend)) {
                    if (read_only == null) {
                        read_only = backend;
                        read_only_value = reading;
                    }
                    continue;
                }
                self.active = backend;
                self.noteSuccess();
                return reading;
            }
            if (read_only) |backend| {
                self.active = backend;
                // Display data, not a live writable path: count it as a miss
                // so the retry deadline bounds the search for a replacement.
                self.noteFailure(now);
                return read_only_value;
            }
            self.noteFailure(now);
            return null;
        }

        fn walkWrite(self: *Self, skip: *const Backend, value: Reading) bool {
            for (self.backends) |*backend| {
                if (backend == skip) continue;
                if (!isWritable(backend)) continue;
                _ = backend.read() orelse continue;
                if (backend.write(value)) {
                    self.active = backend;
                    self.noteSuccess();
                    return true;
                }
            }
            return false;
        }

        fn walkSecondary(self: *Self, skip: *const Backend) bool {
            for (self.backends) |*backend| {
                if (backend == skip) continue;
                if (!isWritable(backend)) continue;
                const reading = backend.read() orelse continue;
                const action = backend.secondary orelse continue;
                if (action(reading)) {
                    self.active = backend;
                    self.noteSuccess();
                    return true;
                }
            }
            return false;
        }

        fn noteSuccess(self: *Self) void {
            self.failures = 0;
            self.failed_at_ms = 0;
            self.retry_at_ms = 0;
        }

        fn noteFailure(self: *Self, now: i64) void {
            if (self.failures < std.math.maxInt(u8)) self.failures += 1;
            self.failed_at_ms = now;
            self.retry_at_ms = if (self.failures >= self.tolerance) now + self.retry_ms else 0;
        }

        fn canWalk(self: *Self, now: i64) bool {
            if (self.retry_at_ms == 0 or now >= self.retry_at_ms) return true;
            if (self.early) |early| {
                if (early(now, self.failed_at_ms, self.retry_at_ms)) {
                    self.failures = 0;
                    self.retry_at_ms = 0;
                    return true;
                }
            }
            return false;
        }
    };
}

/// Commit scheduler for scroll/drag events, declared by the interaction shell.
pub const Throttle = shell.Throttle;

/// The bar-module binding for control `i`: the shell owns the hook
/// construction, while this wrapper keeps the marker the generated segment
/// registry discovers.
pub fn segmentFor(comptime i: usize) contract.Segment {
    return shell.segmentFor(i);
}

pub const segments: [subs.len]contract.Segment = blk: {
    var out: [subs.len]contract.Segment = undefined;
    for (0..subs.len) |i| out[i] = segmentFor(i);
    break :blk out;
};
