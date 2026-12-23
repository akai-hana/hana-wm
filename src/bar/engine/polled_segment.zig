//! Shared polled-segment lifecycle: arm-on-first-draw, poll deadline, and redraw/width notifications.

const core = @import("core");
const contract = @import("bar.contract");
const segmod = @import("segment");

pub const CoreState = struct { armed: bool = false, pending_redraw: bool = false, next_read_ms: i64 = 0 };

pub fn Lifecycle(comptime P: type) type {
    return struct {
        fn state(idx: usize) *P.State {
            return &P.states()[idx];
        }

        pub fn widthStateFor(comptime idx: usize) type {
            return segmod.widthState(P.name(idx));
        }

        pub fn invalidateWidthFor(comptime idx: usize) void {
            widthStateFor(idx).invalidate();
        }

        pub fn disarmFor(idx: usize) void {
            state(idx).core = .{};
        }

        pub fn arm(idx: usize) void {
            const segmentState = &state(idx).core;
            if (segmentState.armed) return;
            segmentState.armed = true;
            P.onArm(idx);
            _ = P.read(idx);
            segmentState.next_read_ms = core.monotonicMs() + P.intervalAfterRead(idx);
        }

        pub fn pollDeadlineMsFor(idx: usize) i32 {
            const segmentState = &state(idx).core;
            if (!segmentState.armed) return -1;
            var deadline = segmentState.next_read_ms;
            if (P.extraDeadlineMs(idx)) |extra| deadline = @min(deadline, extra);
            const left = deadline - core.monotonicMs();
            if (left <= 0) return 0;
            return @intCast(@min(left, P.deadlineCapMs(idx)));
        }

        pub fn onPollWakeupFor(idx: usize) void {
            const segmentState = &state(idx).core;
            if (!segmentState.armed) return;
            P.beforeRead(idx);
            const now = core.monotonicMs();
            if (now < segmentState.next_read_ms) return;
            const changed = P.read(idx);
            segmentState.next_read_ms = now + P.intervalAfterRead(idx);
            if (changed) segmentState.pending_redraw = true;
        }

        pub fn consumeRedrawRequestFor(comptime idx: usize) bool {
            const segmentState = &state(idx).core;
            const pending = segmentState.pending_redraw;
            segmentState.pending_redraw = false;
            const width = if (P.width_redraw_on_consume)
                widthStateFor(idx).consumeRedrawRequest()
            else
                false;
            return pending or width;
        }

        pub fn naturalWidthFor(comptime idx: usize, frame: *const contract.Frame, fallback: u16) u16 {
            if (!P.present(idx)) return 0;
            if (P.reserveProbe(idx)) |probe|
                return widthStateFor(idx).resolved(probe);
            return widthStateFor(idx).naturalWidth(frame, fallback);
        }

        pub fn onPaintedFor(comptime idx: usize, width: u16) void {
            widthStateFor(idx).store(width);
            if (P.width_redraw_on_paint and widthStateFor(idx).consumeRedrawRequest())
                state(idx).core.pending_redraw = true;
        }

        pub fn segmentFor(comptime idx: usize, base: contract.Segment, invalidate_hook: *const fn () void) contract.Segment {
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
