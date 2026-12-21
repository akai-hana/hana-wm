//! Pure ICCCM reply parsing: WM_CLASS split and WM_NORMAL_HINTS walk.

const std = @import("std");
const model = @import("model");
const scaling = @import("scaling");

pub const WmClass = struct { instance: []const u8, class: []const u8 };

/// Splits "instance\x00class\x00"; trailing nulls trimmed per component.
pub fn parseWmClass(data: []const u8) ?WmClass {
    const sep = std.mem.indexOfScalar(u8, data, 0) orelse return null;
    const class_raw = if (sep + 1 < data.len) data[sep + 1 ..] else "";
    const class_end = std.mem.indexOfScalar(u8, class_raw, 0) orelse class_raw.len;
    return .{ .instance = data[0..sep], .class = class_raw[0..class_end] };
}

const p_min_size: u32 = 0x10;
const p_max_size: u32 = 0x20;
const p_resize_inc: u32 = 0x40;
const p_aspect: u32 = 0x80;
const p_base_size: u32 = 0x100;
pub const wm_normal_hints_long_length: u32 = 18;

const SizePair = struct { width: u16, height: u16 };

fn extractFieldPair(fields: [*]const u32, field_count: u32, want: bool, comptime off: usize) SizePair {
    if (want and field_count >= off + 2) return .{ .width = scaling.clampToU16(fields[off]), .height = scaling.clampToU16(fields[off + 1]) };
    return .{ .width = 0, .height = 0 };
}

/// Parses WM_NORMAL_HINTS into SizeHints; null when unconstrained. PMin/PBase
/// both raise the floor; PBase stays separate for tiling increment origin.
/// PAspect uses dwm's y/x min, x/y max convention.
pub fn parse(fields: [*]const u32, field_count: u32) ?model.SizeHints {
    if (field_count == 0) return null;
    const flags = fields[0];
    const want_min = flags & p_min_size != 0;
    const want_base = flags & p_base_size != 0;
    const want_max = flags & p_max_size != 0;
    const want_inc = flags & p_resize_inc != 0;
    const want_asp = flags & p_aspect != 0;
    if (!want_min and !want_base and !want_max and !want_inc and !want_asp) return null;
    const min_pair = extractFieldPair(fields, field_count, want_min, 5);
    const base_pair = extractFieldPair(fields, field_count, want_base, 15);
    const max_pair = extractFieldPair(fields, field_count, want_max, 7);
    const inc_pair = extractFieldPair(fields, field_count, want_inc, 9);
    const asp_ok = want_asp and field_count >= 15;
    const min_aspect = if (asp_ok and fields[11] > 0) @as(f32, @floatFromInt(fields[12])) / @as(f32, @floatFromInt(fields[11])) else 0.0;
    const max_aspect = if (asp_ok and fields[14] > 0) @as(f32, @floatFromInt(fields[13])) / @as(f32, @floatFromInt(fields[14])) else 0.0;
    return .{
        .min_width = @max(min_pair.width, base_pair.width),
        .min_height = @max(min_pair.height, base_pair.height),
        .base_width = base_pair.width,
        .base_height = base_pair.height,
        .max_width = max_pair.width,
        .max_height = max_pair.height,
        .inc_width = inc_pair.width,
        .inc_height = inc_pair.height,
        .min_aspect = min_aspect,
        .max_aspect = max_aspect,
    };
}
