//! Unit tests for the shared slider backend ladder. The ladder takes its
//! backends as plain function pointers, so these tests drive it with a
//! synthetic backend table and pin the latch, fallback, read-only and
//! negative-cache contracts the brightness and volume sliders rely on.

// build-gate: seg_slider

const std = @import("std");
const slider = @import("bar.slider");

const Ladder = slider.Ladder(u8);
const Backend = Ladder.Backend;

var a_read_value: ?u8 = 8;
var a_write_ok: bool = true;
var a_writable: bool = true;
var a_reads: u32 = 0;
var a_writes: u32 = 0;
var a_written: u8 = 0;
var a_secondary_ok: bool = true;
var a_secondaries: u32 = 0;

var b_read_value: ?u8 = 80;
var b_write_ok: bool = true;
var b_reads: u32 = 0;
var b_writes: u32 = 0;
var b_written: u8 = 0;
var b_secondary_ok: bool = true;
var b_secondaries: u32 = 0;
var b_secondary_arg: ?u8 = null;

var early_allow: bool = false;
var early_calls: u32 = 0;

fn resetState() void {
    a_read_value = 8;
    a_write_ok = true;
    a_writable = true;
    a_reads = 0;
    a_writes = 0;
    a_written = 0;
    a_secondary_ok = true;
    a_secondaries = 0;
    b_read_value = 80;
    b_write_ok = true;
    b_reads = 0;
    b_writes = 0;
    b_written = 0;
    b_secondary_ok = true;
    b_secondaries = 0;
    b_secondary_arg = null;
    early_allow = false;
    early_calls = 0;
}

fn aRead() ?u8 {
    a_reads += 1;
    return a_read_value;
}

fn aWrite(v: u8) bool {
    a_writes += 1;
    if (!a_write_ok) return false;
    a_written = v;
    return true;
}

fn aWritable() bool {
    return a_writable;
}

fn aSecondary(_: u8) bool {
    a_secondaries += 1;
    return a_secondary_ok;
}

fn bRead() ?u8 {
    b_reads += 1;
    return b_read_value;
}

fn bWrite(v: u8) bool {
    b_writes += 1;
    if (!b_write_ok) return false;
    b_written = v;
    return true;
}

fn bSecondary(v: u8) bool {
    b_secondaries += 1;
    b_secondary_arg = v;
    return b_secondary_ok;
}

fn earlyHook(_: i64, _: i64, _: i64) bool {
    early_calls += 1;
    return early_allow;
}

const backend_a: Backend = .{
    .read = aRead,
    .write = aWrite,
    .secondary = aSecondary,
    .writable = aWritable,
    .immediate = false,
};
const backend_b: Backend = .{
    .read = bRead,
    .write = bWrite,
    .secondary = bSecondary,
    .immediate = true,
};
const backend_plain: Backend = .{
    .read = bRead,
    .write = bWrite,
    .immediate = true,
};
const backends = [_]Backend{ backend_a, backend_b };
const read_only_backends = [_]Backend{ .{
    .read = aRead,
    .write = aWrite,
    .writable = aWritable,
}, .{
    .read = bRead,
    .write = bWrite,
    .secondary = bSecondary,
    .immediate = true,
} };

test "ladder latches the first answering backend and routes every direction through it" {
    resetState();
    defer resetState();
    var l: Ladder = .{ .backends = &backends, .retry_ms = 1000 };

    try std.testing.expectEqual(@as(?u8, 8), l.read(0));
    try std.testing.expect(l.active == &backends[0]);
    try std.testing.expectEqual(@as(u32, 1), a_reads);
    try std.testing.expectEqual(@as(u32, 0), b_reads);
    try std.testing.expect(l.writable());
    try std.testing.expect(!l.isImmediate());

    try std.testing.expect(l.write(42));
    try std.testing.expectEqual(@as(u8, 42), a_written);
    try std.testing.expectEqual(@as(u32, 1), a_writes);
    try std.testing.expectEqual(@as(u32, 0), b_writes);

    // A failed read drops the latch and walks the remaining backends in order.
    a_read_value = null;
    try std.testing.expectEqual(@as(?u8, 80), l.read(10));
    try std.testing.expect(l.active == &backends[1]);
    try std.testing.expect(l.isImmediate());

    try std.testing.expect(l.write(55));
    try std.testing.expectEqual(@as(u8, 55), b_written);
    try std.testing.expectEqual(@as(u32, 1), b_writes);
}

test "ladder write failure falls through to the next backend that can answer and write" {
    resetState();
    defer resetState();
    var l: Ladder = .{ .backends = &backends, .retry_ms = 1000 };

    try std.testing.expectEqual(@as(?u8, 8), l.read(0));

    a_write_ok = false;
    try std.testing.expect(l.write(64));
    try std.testing.expectEqual(@as(u32, 1), a_writes);
    try std.testing.expectEqual(@as(u32, 1), b_writes);
    try std.testing.expectEqual(@as(u8, 64), b_written);
    try std.testing.expect(l.active == &backends[1]);

    // Without a latched backend there is nothing to route a write through.
    l.active = null;
    try std.testing.expect(!l.write(10));
    try std.testing.expectEqual(@as(u32, 1), b_writes);
}

test "ladder secondary action falls through on failure and leaves an inapplicable latch intact" {
    resetState();
    defer resetState();
    var l: Ladder = .{ .backends = &backends, .retry_ms = 1000 };

    // Nothing latched yet: there is no backend to run the action through.
    try std.testing.expect(!l.secondary(0));

    try std.testing.expectEqual(@as(?u8, 8), l.read(0));
    a_secondary_ok = false;
    // A's toggle fails, so the latch drops and the walk reaches B's toggle,
    // which succeeds and becomes the new latch. B receives B's current
    // reading, not the stale value the failed backend was given.
    try std.testing.expect(l.secondary(0));
    try std.testing.expectEqual(@as(u32, 1), a_secondaries);
    try std.testing.expectEqual(@as(u32, 1), b_secondaries);
    try std.testing.expectEqual(@as(?u8, 80), b_secondary_arg);
    try std.testing.expect(l.active == &backends[1]);

    // An active backend without the action refuses without unlatching.
    l.latch(&backend_plain);
    try std.testing.expect(!l.secondary(0));
    try std.testing.expect(l.active == &backend_plain);
}

test "ladder read-only backend is used for display only when no writable backend answers" {
    resetState();
    defer resetState();
    var l: Ladder = .{ .backends = &read_only_backends, .retry_ms = 1000 };

    a_writable = false;
    a_read_value = 7;
    b_read_value = null;
    try std.testing.expectEqual(@as(?u8, 7), l.read(0));
    try std.testing.expect(l.active != null);
    try std.testing.expect(!l.writable());
    try std.testing.expect(!l.isImmediate());
    try std.testing.expectEqual(@as(u32, 1), a_reads);
    try std.testing.expectEqual(@as(u32, 1), b_reads);

    // When a full read/write backend answers, the read-only one is skipped.
    l.reset();
    b_read_value = 90;
    try std.testing.expectEqual(@as(?u8, 90), l.read(1));
    try std.testing.expect(l.active == &read_only_backends[1]);
    try std.testing.expect(l.writable());
    try std.testing.expect(l.isImmediate());
}

test "ladder negative-caches total failure after tolerance and retries at the deadline" {
    resetState();
    defer resetState();
    var l: Ladder = .{ .backends = &backends, .retry_ms = 1000, .tolerance = 2 };

    a_read_value = null;
    b_read_value = null;
    try std.testing.expectEqual(@as(?u8, null), l.read(100));
    try std.testing.expectEqual(@as(u32, 1), a_reads);
    try std.testing.expectEqual(@as(u32, 1), b_reads);
    try std.testing.expectEqual(@as(i64, 0), l.retry_at_ms);

    try std.testing.expectEqual(@as(?u8, null), l.read(101));
    try std.testing.expectEqual(@as(u32, 2), a_reads);
    try std.testing.expectEqual(@as(i64, 1101), l.retry_at_ms);

    // Inside the cooldown the backend table is not touched at all.
    try std.testing.expectEqual(@as(?u8, null), l.read(1050));
    try std.testing.expectEqual(@as(u32, 2), a_reads);
    try std.testing.expectEqual(@as(u32, 2), b_reads);

    // Even a backend that has since started answering stays untouched until
    // the deadline.
    b_read_value = 30;
    try std.testing.expectEqual(@as(?u8, null), l.read(1100));
    try std.testing.expectEqual(@as(u32, 2), a_reads);

    // At the deadline the walk runs again and latches the now-working backend.
    try std.testing.expectEqual(@as(?u8, 30), l.read(1101));
    try std.testing.expect(l.active == &backends[1]);
    try std.testing.expectEqual(@as(u8, 0), l.failures);
    try std.testing.expectEqual(@as(i64, 0), l.retry_at_ms);
}

test "ladder early hook can shorten the cooldown and success clears failure state" {
    resetState();
    defer resetState();
    var l: Ladder = .{
        .backends = &backends,
        .retry_ms = 1000,
        .tolerance = 1,
        .early = earlyHook,
    };

    a_read_value = null;
    b_read_value = null;
    try std.testing.expectEqual(@as(?u8, null), l.read(100));
    try std.testing.expectEqual(@as(i64, 1100), l.retry_at_ms);

    try std.testing.expectEqual(@as(?u8, null), l.read(101));
    try std.testing.expectEqual(@as(u32, 1), early_calls);
    try std.testing.expectEqual(@as(u32, 1), a_reads);

    // The hook vetoes the walk, then allows it: the cooldown is cleared and the
    // newly working backend is latched.
    a_read_value = 12;
    early_allow = true;
    try std.testing.expectEqual(@as(?u8, 12), l.read(102));
    try std.testing.expectEqual(@as(u32, 2), early_calls);
    try std.testing.expect(l.active == &backends[0]);
    try std.testing.expectEqual(@as(u32, 0), l.failures);

    // A hook is not consulted once the normal deadline has passed.
    try std.testing.expectEqual(@as(u32, 2), early_calls);
    try std.testing.expectEqual(@as(?u8, 12), l.read(1200));
    try std.testing.expectEqual(@as(u32, 2), early_calls);
}

test "ladder reset and explicit latch clear resolved state and cooldown" {
    resetState();
    defer resetState();
    var l: Ladder = .{ .backends = &backends, .retry_ms = 1000 };

    a_read_value = null;
    b_read_value = null;
    try std.testing.expectEqual(@as(?u8, null), l.read(0));
    try std.testing.expectEqual(@as(i64, 1000), l.retry_at_ms);

    l.reset();
    try std.testing.expect(l.active == null);
    try std.testing.expect(!l.writable());
    try std.testing.expect(!l.isImmediate());

    // Reset makes the next read walk immediately rather than waiting out the
    // former cooldown.
    a_read_value = 9;
    try std.testing.expectEqual(@as(?u8, 9), l.read(1));
    try std.testing.expect(l.active == &backends[0]);

    l.latch(&backend_b);
    try std.testing.expect(l.active == &backend_b);
    try std.testing.expect(l.isImmediate());
    try std.testing.expect(l.writable());
    try std.testing.expectEqual(@as(i64, 0), l.retry_at_ms);
    try std.testing.expectEqual(@as(u8, 0), l.failures);
}

test "ladder read-only latch retries a writable upgrade on the failure schedule" {
    resetState();
    defer resetState();
    var l: Ladder = .{ .backends = &read_only_backends, .retry_ms = 1000 };

    a_writable = false;
    a_read_value = 7;
    b_read_value = null;
    try std.testing.expectEqual(@as(?u8, 7), l.read(0));
    try std.testing.expect(l.active == &read_only_backends[0]);
    try std.testing.expect(!l.writable());
    try std.testing.expectEqual(@as(u32, 1), a_reads);
    try std.testing.expectEqual(@as(u32, 1), b_reads);

    // Inside the cooldown the display-only reading is served without walking
    // the ladder; only the active read runs.
    try std.testing.expectEqual(@as(?u8, 7), l.read(500));
    try std.testing.expectEqual(@as(u32, 2), a_reads);
    try std.testing.expectEqual(@as(u32, 1), b_reads);

    // At the retry deadline the ladder upgrades to the recovered writable
    // backend without needing a reset or a failed read of the old latch.
    b_read_value = 90;
    try std.testing.expectEqual(@as(?u8, 90), l.read(1000));
    try std.testing.expect(l.active == &read_only_backends[1]);
    try std.testing.expect(l.writable());
    try std.testing.expect(l.isImmediate());
    // The upgrade walk skipped the already-read read-only latch.
    try std.testing.expectEqual(@as(u32, 3), a_reads);
    try std.testing.expectEqual(@as(u32, 2), b_reads);
}

test "ladder secondary from a read-only latch without its own action walks to a writable backend" {
    resetState();
    defer resetState();
    var l: Ladder = .{ .backends = &read_only_backends, .retry_ms = 1000 };

    a_writable = false;
    a_read_value = 7;
    b_read_value = null;
    try std.testing.expectEqual(@as(?u8, 7), l.read(0));
    try std.testing.expect(l.active == &read_only_backends[0]);
    try std.testing.expect(!l.writable());

    b_read_value = 80;
    try std.testing.expect(l.secondary(0));
    try std.testing.expect(l.active == &read_only_backends[1]);
    try std.testing.expectEqual(@as(u32, 1), b_secondaries);
    try std.testing.expectEqual(@as(?u8, 80), b_secondary_arg);
}

test "ladder write and secondary skip a read-only latch and land on a writable backend" {
    resetState();
    defer resetState();
    var l: Ladder = .{ .backends = &read_only_backends, .retry_ms = 1000 };

    a_writable = false;
    a_read_value = 7;
    b_read_value = null;
    try std.testing.expectEqual(@as(?u8, 7), l.read(0));

    // A write walks past the read-only latch; it must not call its write hook.
    b_read_value = 80;
    try std.testing.expect(l.write(42));
    try std.testing.expectEqual(@as(u32, 0), a_writes);
    try std.testing.expectEqual(@as(u32, 1), b_writes);
    try std.testing.expect(l.active == &read_only_backends[1]);
    try std.testing.expect(l.writable());
}
