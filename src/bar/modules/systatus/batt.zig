//! Systatus battery readout: charge % of the first battery in `/sys/class/power_supply`.

const std = @import("std");
const systatus = @import("systatus");

const battery_probe_slots: usize = 8;

pub fn parseCapacity(contents: []const u8) ?u8 {
    const v = std.fmt.parseUnsigned(u8, std.mem.trim(u8, contents, " \n"), 10) catch return null;
    if (v > 100) return null;
    return v;
}

const BattState = struct { num: [16]u8 = undefined };
var battState: BattState = .{};

fn read() ?systatus.Sample {
    for (0..battery_probe_slots) |i| {
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/sys/class/power_supply/BAT{d}/capacity", .{i}) catch return null;
        var cb: [16]u8 = undefined;
        const r = systatus.readFileChecked(path, &cb) orelse continue;
        if (r.truncated) continue;
        // An unreadable/invalid slot is not fatal: try the next battery, and
        // report absence only once every probed slot has come up empty.
        if (parseCapacity(r.bytes)) |v| return systatus.percentSample(&battState.num, v);
    }
    return null;
}

pub const sub: systatus.Sub = .{ .name = "batt", .label = "BAT", .read = read };
