//! Shared polled-segment lifecycle: arm-on-first-draw, poll deadline, the
//! wakeup/read/reschedule cycle, dirty-redraw debt, and the width-state
//! handoff. Packages keep their own state and behavior in a comptime policy;
//! this file imports no package, so slider and systatus both reach it through
//! the engine vocabulary they already share.
//!
//! A package embeds `CoreState` in each per-slot state and instantiates
//! `Lifecycle(Policy)`. Policy members are the seams where the two polled
//! segments intentionally differ (cadence, throttle flush, absent backoff,
//! width reservation); everything else lives here once.

const core = @import("core");
const contract = @import("bar.contract");
const segmod = @import("segment");

/// Lifecycle fields shared by every polled segment. Packages embed this in
/// their per-slot state and keep their own fields beside it.
pub const CoreState = struct {
    /// Set by the slot's first draw (which arms it): an unconfigured slot
    /// must never wake the loop.
    armed: bool = false,
    /// Dirty-repaint debt owned by the module: a changed read, a committed
    /// value, or a width re-layout.
    pending_redraw: bool = false,
    /// Absolute next read deadline.
    next_read_ms: i64 = 0,
};

/// Builds the lifecycle functions for a package policy. `P` supplies:
///   - `State` and `states()`: the per-slot state array; each element embeds
///     `CoreState` as its `core` field.
///   - `name(comptime idx)`: the width-state tag (one per segment name).
///   - `intervalAfterRead`: cadence at arm and after a read.
///   - `read(idx) bool`: one read, true when the display changed.
///   - `beforeRead(idx)`: pre-read work (a slider's owed-commit flush).
///   - `extraDeadlineMs(idx)`: an optional second deadline (owed commit).
///   - `deadlineCapMs(idx)`: clamp for a single scheduled wake.
///   - `onArm(idx)`: one-time wiring when the first draw arms the slot.
///   - `present(idx)`, `reserveProbe(idx)`: reservation policy.
///   - `width_redraw_on_consume` / `width_redraw_on_paint`: where a width
///     change becomes redraw debt.
/// Everything else lives here once.
pub fn Lifecycle(comptime P: type) type {
    return struct {
        fn state(idx: usize) *P.State {
            return &P.states()[idx];
        }

        /// The shared `segmod.widthState` singleton for this slot's name:
        /// owns the store / consumeRedrawRequest / resolved triple, and is
        /// the one denominator for reservation and hit-testing.
        pub fn widthStateFor(comptime idx: usize) type {
            return segmod.widthState(P.name(idx));
        }

        /// Drop this slot's cached painted width (bar reuse/reload).
        pub fn invalidateWidthFor(comptime idx: usize) void {
            widthStateFor(idx).invalidate();
        }

        /// Clear this slot's poll/redraw lifecycle (config reload): a segment
        /// removed from the layout stays unconfigured instead of continuing to
        /// wake the loop and drain redraws forever; a surviving segment re-arms
        /// on its next draw.
        pub fn disarmFor(idx: usize) void {
            state(idx).core = .{};
        }

        /// First draw arms the slot: prime the value before its own cadence,
        /// then start the deadline. A no-op once armed.
        pub fn arm(idx: usize) void {
            const st = &state(idx).core;
            if (st.armed) return;
            st.armed = true;
            P.onArm(idx);
            _ = P.read(idx);
            st.next_read_ms = core.monotonicMs() + P.intervalAfterRead(idx);
        }

        /// Milliseconds until the loop should wake this slot, or -1 while
        /// unarmed. The earliest of the read cadence and the policy's extra
        /// deadline (a slider's owed commit flush), clamped to the policy's
        /// cap so one wake can never be scheduled arbitrarily far ahead.
        pub fn pollDeadlineMsFor(idx: usize) i32 {
            const st = &state(idx).core;
            if (!st.armed) return -1;
            var deadline = st.next_read_ms;
            if (P.extraDeadlineMs(idx)) |extra| deadline = @min(deadline, extra);
            const left = deadline - core.monotonicMs();
            if (left <= 0) return 0;
            return @intCast(@min(left, P.deadlineCapMs(idx)));
        }

        /// The loop's wakeup: run the policy's pre-read work (a slider's
        /// owed flush), then read only when the deadline is actually due.
        /// The reschedule uses the clock captured BEFORE the read, so a slow
        /// read cannot push the next deadline out, and the policy sees the
        /// post-read state (systatus's absent backoff).
        pub fn onPollWakeupFor(idx: usize) void {
            const st = &state(idx).core;
            if (!st.armed) return;
            P.beforeRead(idx);
            const now = core.monotonicMs();
            if (now < st.next_read_ms) return;
            const changed = P.read(idx);
            st.next_read_ms = now + P.intervalAfterRead(idx);
            if (changed) st.pending_redraw = true;
        }

        /// Drains the redraw debt. A package that tracks width requests
        /// separately ORs them in here; the other folds them through
        /// `onPaintedFor`.
        pub fn consumeRedrawRequestFor(comptime idx: usize) bool {
            const st = &state(idx).core;
            const pending = st.pending_redraw;
            st.pending_redraw = false;
            const width = if (P.width_redraw_on_consume)
                widthStateFor(idx).consumeRedrawRequest()
            else
                false;
            return pending or width;
        }

        /// The slot's row reservation: absent slots reserve nothing; a
        /// probe-based policy uses `resolved` (declared width until the first
        /// paint), a raw policy uses the last painted width.
        pub fn naturalWidthFor(
            comptime idx: usize,
            frame: *const contract.Frame,
            fallback: u16,
        ) u16 {
            if (!P.present(idx)) return 0;
            if (P.reserveProbe(idx)) |probe|
                return widthStateFor(idx).resolved(probe);
            return widthStateFor(idx).naturalWidth(frame, fallback);
        }

        /// Where the bar's painted-width report lands: this slot's own width
        /// state. A policy that lets the width change owe its own redraw
        /// folds that request into `pending_redraw` here; the other leaves
        /// it for `consumeRedrawRequestFor`.
        pub fn onPaintedFor(comptime idx: usize, width: u16) void {
            widthStateFor(idx).store(width);
            if (P.width_redraw_on_paint and widthStateFor(idx).consumeRedrawRequest())
                state(idx).core.pending_redraw = true;
        }

        /// Builds one slot's bar-segment binding: the lifecycle hooks all
        /// come from this shared implementation, while `base` carries the
        /// package's own identity, draw, click, and flag fields.
        /// `invalidate_hook` clears package caches on creation/reload beside
        /// the lifecycle's own reset.
        pub fn segmentFor(
            comptime idx: usize,
            base: contract.Segment,
            invalidate_hook: *const fn () void,
        ) contract.Segment {
            const Hooks = struct {
                fn poll() i32 {
                    return pollDeadlineMsFor(idx);
                }
                fn wakeup() void {
                    onPollWakeupFor(idx);
                }
                fn redraw() bool {
                    return consumeRedrawRequestFor(idx);
                }
                fn naturalWidth(frame: *const contract.Frame, fallback: u16) u16 {
                    return naturalWidthFor(idx, frame, fallback);
                }
                fn onPainted(width: u16) void {
                    onPaintedFor(idx, width);
                }
            };
            var seg = base;
            seg.pollTimeoutMs = Hooks.poll;
            seg.onPollWakeup = Hooks.wakeup;
            seg.consumeRedrawRequest = Hooks.redraw;
            seg.naturalWidth = Hooks.naturalWidth;
            seg.onPainted = Hooks.onPainted;
            seg.invalidate = invalidate_hook;
            seg.invalidateReloadCaches = invalidate_hook;
            return seg;
        }
    };
}
