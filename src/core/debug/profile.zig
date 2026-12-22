//! Rolling latency profiler: accumulates `ns` samples up to a window size, then logs avg/min/max and resets.

const std = @import("std");

pub fn WindowedProfiler(comptime enabled_flag: bool, comptime fmt: []const u8, comptime logFn: anytype) type {
    return struct {
        pub const enabled = enabled_flag;
        var count: u64 = 0;
        var total_ns: i128 = 0;
        var min_ns: i128 = std.math.maxInt(i128);
        var max_ns: i128 = 0;
        const window_size: u64 = 200;

        pub fn note(ns: i128) void {
            if (ns < min_ns) min_ns = ns;
            if (ns > max_ns) max_ns = ns;
            total_ns += ns;
            count += 1;
            if (count >= window_size) flush();
        }

        pub fn flush() void {
            if (count == 0) return;
            const avg: f64 = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(count));
            logFn(fmt, .{ count, avg, min_ns, max_ns });
            count = 0;
            total_ns = 0;
            min_ns = std.math.maxInt(i128);
            max_ns = 0;
        }
    };
}
