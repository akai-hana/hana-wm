//! Systatus CPU readout.

const std = @import("std");
const systatus = @import("systatus");

pub const Sample = struct { total: u64, idle: u64 };

pub fn parseCpuLine(s: []const u8) ?Sample {
    if (!std.mem.startsWith(u8, s, "cpu ")) return null;

    // ONLY the leading aggregate line, and only the part of the input up
    // to its newline. Two reasons, both load-bearing:
    //
    //  - /proc/stat continues with one line PER logical CPU ("cpu0", ...),
    //    so tokenizing the whole buffer walks off the aggregate line into
    //    those; a kernel reporting fewer aggregate counters than the array
    //    holds then fails the whole parse on "cpu0" and the readout
    //    silently vanishes.
    //  - The field count is not fixed: kernels report user nice system idle
    //    iowait irq softirq steal and MAY add guest/guest_nice. A fixed
    //    array silently DROPS the tail, so `total` under-counts and every
    //    derived percentage uses the wrong denominator.
    const line = s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];

    var nums: [16]u64 = undefined;
    var count: usize = 0;
    var toks = std.mem.tokenizeAny(u8, line, " \t\r");
    _ = toks.next() orelse return null; // "cpu"
    while (toks.next()) |tok| : (count += 1) {
        if (count >= nums.len) break;
        nums[count] = std.fmt.parseUnsigned(u64, tok, 10) catch return null;
    }
    if (count == 0) return null;
    // Need at least user/nice/system/idle: below 4 fields `idle` (nums[3])
    // would come from the undefined buffer slot.
    if (count < 4) return null;
    // idle = idle + iowait (fields 4 and 5, one-based). Older kernels stop at
    // idle, hence the guard.
    const idle = if (count >= 5) nums[3] +| nums[4] else nums[3];
    var total: u64 = 0;
    for (nums[0..count]) |v| total += v;
    return .{ .total = total, .idle = idle };
}

pub fn utilBetween(prev: Sample, cur: Sample) ?u8 {
    if (prev.total == 0 or cur.total < prev.total) return null;
    const d_total = cur.total - prev.total;
    if (d_total == 0) return 0;
    const d_idle = cur.idle -| prev.idle;
    const busy = (d_total -| d_idle) * 100 / d_total;
    return @intCast(@min(busy, 100));
}

pub fn bootAverage(cur: Sample) ?u8 {
    // Computed directly rather than via a zeroed predecessor to
    // `utilBetween`: that helper treats `total == 0` as an unusable
    // baseline (a rewound counter), and a boot average's legitimately IS zero.
    if (cur.total == 0) return null;
    const busy = cur.total -| cur.idle;
    return @intCast(@min(busy * 100 / cur.total, 100));
}

const CpuState = struct { prev: ?Sample = null, num: [16]u8 = undefined };
var cpuState: CpuState = .{};

pub fn aggregateLineComplete(bytes: []const u8, truncated: bool) bool {
    if (!truncated) return true;
    return std.mem.indexOfScalar(u8, bytes, '\n') != null;
}

fn read() ?systatus.Sample {
    // Sized for the aggregate LINE, not for the file: see the module note on
    // why a short read is expected here rather than an I/O failure.
    var buf: [512]u8 = undefined;
    const r = systatus.readFileChecked("/proc/stat", &buf) orelse return null;
    if (!aggregateLineComplete(r.bytes, r.truncated)) return null;
    const cur = parseCpuLine(r.bytes) orelse return null;

    const pct = if (cpuState.prev) |prev|
        utilBetween(prev, cur)
    else
        bootAverage(cur);
    cpuState.prev = cur;
    return systatus.percentSample(&cpuState.num, pct orelse return null);
}

pub const sub: systatus.Sub = .{ .name = "cpu", .label = "CPU", .read = read };
