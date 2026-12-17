//! Tests for the display-free half of DPI resolution (display/dpi.zig).
//!
//! The formula exists so these could be written at all: the Xft.dpi parser is a
//! hand-rolled parser over a USER-EDITABLE X resource string.

const std = @import("std");
const testing = std.testing;

const dpi = @import("dpi");
const types = @import("types");

fn expectClose(expected: f32, actual: f32) !void {
    try testing.expect(@abs(expected - actual) < 0.01);
}

test "parseXftDpi reads a plain entry" {
    try expectClose(96.0, dpi.parseXftDpi("Xft.dpi:\t96").?);
    try expectClose(144.0, dpi.parseXftDpi("Xft.dpi:  144  ").?);
}

test "parseXftDpi stops at the newline and ignores later entries" {
    const rm = "*background:\t#000000\nXft.dpi:\t120\nXft.antialias:\ttrue\n";
    try expectClose(120.0, dpi.parseXftDpi(rm).?);
}

test "parseXftDpi finds the entry wherever it sits" {
    // The real Xft.dpi is never first: RESOURCE_MANAGER starts with the
    // client's own resources.
    const rm = "Xcursor.size:\t24\nXft.antialias:\ttrue\nXft.dpi:\t168\n*background:\t#202020";
    try expectClose(168.0, dpi.parseXftDpi(rm).?);
}

test "parseXftDpi rejects absent, empty and unparseable values" {
    try testing.expect(dpi.parseXftDpi("") == null);
    try testing.expect(dpi.parseXftDpi("*background:\t#000000") == null);
    try testing.expect(dpi.parseXftDpi("Xft.dpi:") == null);
    try testing.expect(dpi.parseXftDpi("Xft.dpi:\n") == null);
    try testing.expect(dpi.parseXftDpi("Xft.dpi:\tabc") == null);
    // A DIFFERENT key whose name ends in "Xft.dpi:" is not hana's setting: a
    // plain substring match reads "NotXft.dpi" as hana's own setting and
    // silently overrides the real resolution.
    try testing.expect(dpi.parseXftDpi("NotXft.dpi:\t96") == null);
    try testing.expect(dpi.parseXftDpi("MyXft.dpi:\t144") == null);
}

test "calcDpiFromGeometry averages the two axes" {
    // A 1920x1080 panel reported as 508mm x 285mm (~96 dpi).
    const g = dpi.Geometry{ .width_px = 1920, .height_px = 1080, .width_mm = 508, .height_mm = 285 };
    // 1920/508mm and 1080/285mm are not the same axis DPI; the formula
    // averages them, so this is ~96.13, not exactly 96.
    try expectClose(96.13, dpi.calcDpiFromGeometry(g).?);
}

test "calcDpiFromGeometry returns null on a 0mm screen" {
    // Virtual/headless X reports 0mm; this must not divide by zero.
    try testing.expect(dpi.calcDpiFromGeometry(.{ .width_px = 1920, .height_px = 1080, .width_mm = 0, .height_mm = 285 }) == null);
    try testing.expect(dpi.calcDpiFromGeometry(.{ .width_px = 1920, .height_px = 1080, .width_mm = 508, .height_mm = 0 }) == null);
    try testing.expect(dpi.calcDpiFromGeometry(.{ .width_px = 0, .height_px = 0, .width_mm = 0, .height_mm = 0 }) == null);
}

test "isReasonableDpi rejects the values that would break font metrics" {
    try testing.expect(!dpi.isReasonableDpi(0));
    try testing.expect(!dpi.isReasonableDpi(-96));
    try testing.expect(!dpi.isReasonableDpi(std.math.nan(f32)));
    try testing.expect(!dpi.isReasonableDpi(std.math.inf(f32)));
    try testing.expect(!dpi.isReasonableDpi(49.9));
    try testing.expect(!dpi.isReasonableDpi(300.1));

    // Band edges are inclusive, and the common values are inside it.
    try testing.expect(dpi.isReasonableDpi(50.0));
    try testing.expect(dpi.isReasonableDpi(300.0));
    try testing.expect(dpi.isReasonableDpi(96.0));
    try testing.expect(dpi.isReasonableDpi(192.0));
}

test "parseXftDpi matches the real key after a decoy sharing its tail" {
    // The decoy is first; the real binding later on its own line still wins.
    try expectClose(120.0, dpi.parseXftDpi("NotXft.dpi:\t96\nXft.dpi:\t120").?);
    // A longer key that merely starts the same way is not a match.
    try testing.expect(dpi.parseXftDpi("Xft.dpi2:\t96") == null);
    // Repeated occurrences: the first LINE-START match is the one that counts.
    try expectClose(96.0, dpi.parseXftDpi("Xft.dpi:\t96\nXft.dpi:\t144").?);
}

test "scaleBarHeight clamps huge authored values instead of trapping" {
    // A pathological absolute height must reach the policy clamp, not trap in
    // @intFromFloat on the way there.
    try testing.expectEqual(dpi.bar_height_policy.max_px, dpi.scaleBarHeight(types.ScalableValue.absolute(1e30), 1080));
    try testing.expectEqual(dpi.bar_height_policy.min_px, dpi.scaleBarHeight(types.ScalableValue.absolute(-1e30), 1080));
}

test "NaN scalable values clamp to the minimum instead of trapping" {
    const nan = std.math.nan(f32);
    try testing.expectEqual(@as(u16, 1), dpi.scaleFontSizeForHeight(types.ScalableValue.percentage(nan), 1080));
    try testing.expectEqual(dpi.bar_height_policy.min_px, dpi.scaleBarHeight(types.ScalableValue.absolute(nan), 1080));
}
