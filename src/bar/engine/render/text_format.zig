//! Bar text formatting: percentage/state span expansion and value-range bounds for styled segments.

const std = @import("std");

pub const ValueRange = struct { start: usize, len: usize };

pub fn valueRange(text: []const u8, start: usize, len: usize) ?ValueRange {
    // Empty span collapses to single-colour; a whole-string span is legal.
    if (len == 0) return null;
    // Each bound guards the addition against wrapping in ReleaseFast.
    if (len > text.len) return null;
    if (start >= text.len) return null;
    if (start + len > text.len) return null;
    return .{ .start = start, .len = len };
}

pub const Label = struct { text: []const u8, value_start: usize = 0, value_len: usize = 0 };

pub fn renderLineValue(format: []const u8, pct: u8, state: ?[]const u8, buf: []u8) Label {
    var n: usize = 0;
    var i: usize = 0;
    var value_start: usize = 0;
    var value_len: usize = 0;
    while (i < format.len and n < buf.len) {
        if (format[i] == '{') {
            if (state != null and std.mem.startsWith(u8, format[i..], "{state}")) {
                const s = state.?;
                if (n + s.len > buf.len) break;
                @memcpy(buf[n..][0..s.len], s);
                n += s.len;
                i += 7;
                continue;
            }
            if (std.mem.startsWith(u8, format[i..], "{pct}")) {
                var b: [16]u8 = undefined;
                const ps = std.fmt.bufPrint(&b, "{d}", .{pct}) catch break;
                if (n + ps.len > buf.len) break;
                @memcpy(buf[n..][0..ps.len], ps);
                const ok_percent = i + 5 < format.len and format[i + 5] == '%';
                const span = ps.len + @intFromBool(ok_percent and n + ps.len < buf.len);
                if (value_len == 0) {
                    value_start = n;
                    value_len = span;
                }
                n += ps.len;
                i += 5;
                continue;
            }
        }
        buf[n] = format[i];
        n += 1;
        i += 1;
    }
    return .{ .text = buf[0..n], .value_start = value_start, .value_len = value_len };
}
