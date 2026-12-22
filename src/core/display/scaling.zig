//! Canonical scaling formulas: pure functions over ScalableValue (no DPI or global state).

const std = @import("std");

pub inline fn asRatio(value: anytype) f32 {
    return if (value.is_percentage) value.value / 100.0 else value.value;
}

pub inline fn scaleToPixels(value: anytype, reference: f32) f32 {
    return if (value.is_percentage) reference * (value.value / 100.0) else value.value;
}

pub fn scaleBorderWidth(value: anytype, reference_dimension: u16) u16 {
    const v: f32 = if (value.is_percentage)
        (value.value / 100.0) * 0.5 * @as(f32, @floatFromInt(reference_dimension))
    else
        value.value;
    return roundToU16(v, 0.0);
}

pub inline fn roundToU16(v: f32, min: f32) u16 {
    const rounded = @round(v);
    const finite = if (std.math.isNan(rounded)) min else rounded;
    const clamped = std.math.clamp(finite, min, @as(f32, std.math.maxInt(u16)));
    return @intFromFloat(clamped);
}

pub inline fn clampToU16(v: u32) u16 {
    return @intCast(std.math.clamp(v, 0, std.math.maxInt(u16)));
}
