//! The shared polled-segment lifecycle (`engine/polled_segment.zig`): arm once
//! on first draw, poll only while armed, read only when the deadline is due,
//! and turn both a changed read and a changed painted width into one drained
//! redraw debt. slider and systatus differ only through their policy, so these
//! tests pin the policy seams they rely on.

// build-gate: bar

const std = @import("std");
const contract = @import("bar.contract");
const polled = @import("polled_segment");

const TestState = struct {
    core: polled.CoreState = .{},
    reads: u32 = 0,
    changed: bool = false,
};

var g_states: [2]TestState = @splat(.{});

/// Names are per-instantiation width-state tags; two policies cannot share a
/// tag or they would share the painted width.
const names = [_][]const u8{ "polled_test_a", "polled_test_b" };

/// Consume-style policy (systatus): the width request is drained together
/// with the read's redraw debt, and an absent slot reserves nothing.
const ConsumePolicy = struct {
    pub const State = TestState;
    pub const width_redraw_on_consume = true;
    pub const width_redraw_on_paint = false;

    pub fn states() []TestState {
        return &g_states;
    }
    pub fn name(comptime idx: usize) []const u8 {
        return names[idx];
    }
    pub fn intervalMs(_: usize) i64 {
        return 0;
    }
    pub fn intervalAfterRead(_: usize) i64 {
        return 0;
    }
    pub fn read(idx: usize) bool {
        g_states[idx].reads += 1;
        const changed = g_states[idx].changed;
        g_states[idx].changed = false;
        return changed;
    }
    pub fn beforeRead(_: usize) void {}
    pub fn extraDeadlineMs(_: usize) ?i64 {
        return null;
    }
    pub fn deadlineCapMs(_: usize) i64 {
        return 1000;
    }
    pub fn onArm(_: usize) void {}
    pub fn present(_: usize) bool {
        return true;
    }
    pub fn reserveProbe(idx: usize) ?u16 {
        return if (idx == 0) 42 else null;
    }
};
const Consume = polled.Lifecycle(ConsumePolicy);

const paint_names = [_][]const u8{ "polled_test_paint_a", "polled_test_paint_b" };

/// Paint-style policy (slider): a width change raises the module's own dirty
/// flag from `onPainted`, so the consume step only reports read debt.
const PaintPolicy = struct {
    pub const State = TestState;
    pub const width_redraw_on_consume = false;
    pub const width_redraw_on_paint = true;

    pub fn states() []TestState {
        return &g_states;
    }
    pub fn name(comptime idx: usize) []const u8 {
        return paint_names[idx];
    }
    pub fn intervalMs(_: usize) i64 {
        return 0;
    }
    pub fn intervalAfterRead(_: usize) i64 {
        return 0;
    }
    pub fn read(idx: usize) bool {
        return ConsumePolicy.read(idx);
    }
    pub fn beforeRead(_: usize) void {}
    pub fn extraDeadlineMs(_: usize) ?i64 {
        return null;
    }
    pub fn deadlineCapMs(_: usize) i64 {
        return 1000;
    }
    pub fn onArm(_: usize) void {}
    pub fn present(_: usize) bool {
        return true;
    }
    pub fn reserveProbe(_: usize) ?u16 {
        return null;
    }
};
const Paint = polled.Lifecycle(PaintPolicy);

fn reset(comptime idx: usize) void {
    g_states[idx] = .{};
    Consume.widthStateFor(idx).store(0);
    _ = Consume.widthStateFor(idx).consumeRedrawRequest();
    Paint.widthStateFor(idx).store(0);
    _ = Paint.widthStateFor(idx).consumeRedrawRequest();
}

test "an unarmed slot does not poll, read or owe a redraw" {
    reset(0);
    try std.testing.expectEqual(@as(i32, -1), Consume.pollDeadlineMsFor(0));
    Consume.onPollWakeupFor(0);
    try std.testing.expectEqual(@as(u32, 0), g_states[0].reads);
    try std.testing.expect(!Consume.consumeRedrawRequestFor(0));
}

test "arm primes the slot once and makes the poll due" {
    reset(0);
    Consume.arm(0);
    try std.testing.expectEqual(@as(u32, 1), g_states[0].reads);
    try std.testing.expectEqual(@as(i32, 0), Consume.pollDeadlineMsFor(0));
    // A second first-draw is a no-op: the slot must not re-prime.
    Consume.arm(0);
    try std.testing.expectEqual(@as(u32, 1), g_states[0].reads);
}

test "a due wake reads and turns a change into redraw debt" {
    reset(0);
    Consume.arm(0);
    g_states[0].changed = true;
    Consume.onPollWakeupFor(0);
    try std.testing.expectEqual(@as(u32, 2), g_states[0].reads);
    try std.testing.expect(Consume.consumeRedrawRequestFor(0));
    // Drained exactly once.
    try std.testing.expect(!Consume.consumeRedrawRequestFor(0));
}

test "the reservation uses a probe until first paint, then the painted width" {
    reset(0);
    const frame: *const contract.Frame = undefined;
    try std.testing.expectEqual(@as(u16, 42), Consume.naturalWidthFor(0, frame, 7));
    Consume.onPaintedFor(0, 55);
    try std.testing.expectEqual(@as(u16, 55), Consume.naturalWidthFor(0, frame, 7));
}

test "a raw-width policy reserves nothing before the first paint" {
    reset(1);
    const frame: *const contract.Frame = undefined;
    try std.testing.expectEqual(@as(u16, 0), Consume.naturalWidthFor(1, frame, 7));
    Consume.onPaintedFor(1, 21);
    try std.testing.expectEqual(@as(u16, 21), Consume.naturalWidthFor(1, frame, 7));
}

test "consume-style policies drain a width change with the read debt" {
    reset(0);
    Consume.onPaintedFor(0, 33);
    try std.testing.expect(Consume.consumeRedrawRequestFor(0));
    try std.testing.expect(!Consume.consumeRedrawRequestFor(0));
}

test "paint-style policies raise the dirty flag on the painted-width change" {
    reset(0);
    Paint.onPaintedFor(0, 33);
    try std.testing.expect(Paint.consumeRedrawRequestFor(0));
    try std.testing.expect(!Paint.consumeRedrawRequestFor(0));
}

test "disarm stops polling and drops debt until the slot is re-armed" {
    reset(0);
    Consume.arm(0);
    g_states[0].changed = true;
    Consume.onPollWakeupFor(0);
    Consume.disarmFor(0);
    try std.testing.expectEqual(@as(i32, -1), Consume.pollDeadlineMsFor(0));
    Consume.onPollWakeupFor(0);
    try std.testing.expect(!Consume.consumeRedrawRequestFor(0));
    const reads_before = g_states[0].reads;
    Consume.arm(0);
    try std.testing.expectEqual(reads_before + 1, g_states[0].reads);
}
