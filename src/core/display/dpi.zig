//! DPI detection and scaling utilities: detects display DPI and scales bar metrics and coordinates.

const std = @import("std");

const core = @import("core");
const xcb = core.xcb;

const log = std.log.scoped(.dpi);

const types = @import("types");
const atoms = @import("atoms");
const scaling = @import("scaling");

const baseline_dpi = core.baseline_dpi;

const min_reasonable_dpi: f32 = 50.0;
const max_reasonable_dpi: f32 = 300.0;

const mm_per_inch: f32 = 25.4;

pub const Geometry = struct { width_px: u32, height_px: u32, width_mm: u32, height_mm: u32 };

fn lineStartOf(haystack: []const u8, key: []const u8) ?usize {
    var from: usize = 0;
    while (from + key.len <= haystack.len) {
        const at = std.mem.indexOfPos(u8, haystack, from, key) orelse return null;
        if (at == 0 or haystack[at - 1] == '\n') return at;
        // Not at a line start: keep looking past this occurrence.
        from = at + 1;
    }
    return null;
}

pub fn parseXftDpi(resource_str: []const u8) ?f32 {
    const prefix = "Xft.dpi:";
    const start = lineStartOf(resource_str, prefix) orelse return null;
    const rest_raw = resource_str[start + prefix.len ..];
    const rest = std.mem.trim(u8, rest_raw, " \t");
    // The value ends at the next newline or end of string.
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    const value = std.mem.trim(u8, rest[0..end], " \t\r");
    return std.fmt.parseFloat(f32, value) catch null;
}

pub fn calcDpiFromGeometry(g: Geometry) ?f32 {
    if (g.width_mm == 0 or g.height_mm == 0) return null;
    const width_px: f32 = @floatFromInt(g.width_px);
    const height_px: f32 = @floatFromInt(g.height_px);
    const width_mm: f32 = @floatFromInt(g.width_mm);
    const height_mm: f32 = @floatFromInt(g.height_mm);
    const dpi_x = (width_px / width_mm) * mm_per_inch;
    const dpi_y = (height_px / height_mm) * mm_per_inch;
    return (dpi_x + dpi_y) / 2.0;
}

pub fn isReasonableDpi(dpi: f32) bool {
    return std.math.isFinite(dpi) and dpi >= min_reasonable_dpi and dpi <= max_reasonable_dpi;
}

// Font size percentages are relative to 1080p height, not the screen's own
// resolution, so font sizing degrades more gracefully on smaller screens.
const font_baseline_height: f32 = 1080.0;

const BarHeightPolicy = struct { min_px: u16 = 20, max_px: u16 = 200, default_px: u16 = 24 };

pub const bar_height_policy: BarHeightPolicy = .{};

pub fn clampBarHeight(px: i32) u16 {
    return @intCast(std.math.clamp(px, @as(i32, @intCast(bar_height_policy.min_px)), @as(i32, @intCast(bar_height_policy.max_px))));
}

const resource_manager_max_len: u32 = 1024;

const resource_manager_retry_len: u32 = 4096;

const XftProbe = struct { got_string: bool = false, dpi: ?f32 = null, possibly_truncated: bool = false };

fn probeXftDpi(conn: core.Connection, root: xcb.xcb_window_t, atom: u32, max_len: u32) XftProbe {
    const prop_cookie = xcb.xcb_get_property(conn, 0, root, atom, xcb.XCB_ATOM_STRING, 0, max_len);
    const prop_reply = xcb.xcb_get_property_reply(conn, prop_cookie, null) orelse return .{};
    defer std.c.free(prop_reply);

    if (prop_reply.*.format != 8 or prop_reply.*.type != xcb.XCB_ATOM_STRING) return .{};

    const value_len = xcb.xcb_get_property_value_length(prop_reply);
    if (value_len == 0) return .{};

    const value_ptr = xcb.xcb_get_property_value(prop_reply);
    const resource_str = @as([*]const u8, @ptrCast(value_ptr))[0..@intCast(value_len)];
    return .{
        .got_string = true,
        .dpi = parseXftDpi(resource_str),
        // Truncation is `bytes_after > 0`, not value_len hitting the requested
        // cap (a string of exactly cap length is complete).
        .possibly_truncated = prop_reply.*.bytes_after > 0,
    };
}

fn readXftDpi(conn: core.Connection, screen: core.Screen) ?f32 {
    // Resolve the atom from the shared cache; a request with atom 0 comes
    // back empty, so a cache miss reads as "no Xft.dpi".
    const atom = atoms.getAtomOrZero("RESOURCE_MANAGER");
    const root = screen.root;

    // Xft.dpi is almost always near the start; a smaller first fetch is
    // faster and sufficient.
    const first = probeXftDpi(conn, root, atom, resource_manager_max_len);
    if (first.dpi) |dpi| return dpi;

    // Xft.dpi was not in the first resource_manager_max_len bytes; retry with
    // a larger fetch ONLY when the reply was a string AND was cut short. An
    // untruncated fetch that lacks Xft.dpi genuinely lacks it.
    if (!first.got_string or !first.possibly_truncated) return null;
    return probeXftDpi(conn, root, atom, resource_manager_retry_len).dpi;
}

pub fn detectDpi(conn: core.Connection, screen: core.Screen) f32 {
    if (readXftDpi(conn, screen)) |xft_dpi| {
        if (isReasonableDpi(xft_dpi)) {
            log.info("Using DPI from X resources (Xft.dpi): {d:.1}", .{xft_dpi});
            return xft_dpi;
        }
        log.warn("Ignoring unreasonable Xft.dpi value {d:.1}", .{xft_dpi});
    }

    // The formula is pure and returns null for a 0mm screen (the virtual
    // display case), so the decision and its log stay here.
    const geometry_dpi = calcDpiFromGeometry(.{ .width_px = screen.width_in_pixels, .height_px = screen.height_in_pixels, .width_mm = screen.width_in_millimeters, .height_mm = screen.height_in_millimeters }) orelse {
        log.warn("Display reports 0mm dimensions, using baseline DPI", .{});
        return baseline_dpi;
    };
    if (!isReasonableDpi(geometry_dpi)) {
        log.warn("Calculated DPI {d:.1} seems unreasonable, using baseline DPI", .{geometry_dpi});
        return baseline_dpi;
    }
    log.info("Using geometry-calculated DPI: {d:.1}", .{geometry_dpi});
    return geometry_dpi;
}

pub fn scaleFontSizeForHeight(value: types.ScalableValue, screen_height_px: u16) u16 {
    const screen_height: f32 = @floatFromInt(screen_height_px);
    const raw = if (value.is_percentage)
        value.value * (screen_height / font_baseline_height)
    else
        value.value;
    return scaling.roundToU16(raw, 1.0);
}

pub fn scaleBarHeight(value: types.ScalableValue, screen_height: u16) u16 {
    const screen_height_f: f32 = @floatFromInt(screen_height);
    const scaled_px: f32 = scaling.scaleToPixels(value, screen_height_f);
    // roundToU16 clamps into the u16 range BEFORE the integer cast, so a huge
    // authored height cannot trap in @intFromFloat; clampBarHeight then applies
    // the policy floor and cap together.
    return clampBarHeight(@intCast(scaling.roundToU16(scaled_px, 0.0)));
}
