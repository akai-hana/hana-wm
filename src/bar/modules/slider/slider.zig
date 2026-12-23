//! Slider package core: the `Sub` control contract, the shared pct/geometry ladder, and the generated sub-registry binding.

const std = @import("std");
const bar_config = @import("bar.config");
const contract = @import("bar.contract");
const drawing = @import("drawing");
const shell = @import("shell");

pub const subs = @import("bar.slider_subs").subs;

pub const Write = enum { preview, commit, apply };

pub const CommitCost = enum { immediate, rate_limited };

pub const Sub = struct {
    name: []const u8,
    read_interval_ms: i64 = 5000,
    read_interval_ms_of: ?*const fn () i64 = null,
    level: ?*const fn () ?u8 = null,
    writable: *const fn () bool,
    read: *const fn () bool,
    write: *const fn (Write, u8) void,
    commit_cost: *const fn () CommitCost,
    commit_window_ms: ?i16 = null,
    label: *const fn (*const bar_config.Config, []u8) drawing.Label,
    secondary: ?*const fn () void = null,
    probeNaturalWidth: u16 = 44,
};

pub const Binding = Sub;

pub fn subPresent(sub: Sub) bool {
    if (sub.level) |l| return l() != null;
    return true;
}

pub fn subLevel(sub: Sub) ?u8 {
    const l = sub.level orelse return 0;
    return l();
}

pub fn subLevelOrZero(sub: Sub) u8 {
    return subLevel(sub) orelse 0;
}

pub fn rawFromPct(comptime T: type, pct: u8, min: T, max: T) T {
    if (max <= min) return min;
    const span: i128 = @as(i128, max) - @as(i128, min);
    const lead: i128 = @min(@divTrunc(@as(i128, clampPct(pct)) * span + 50, 100), span);
    return @intCast(@as(i128, min) + lead);
}

pub fn clampPct(v: u8) u8 {
    return @min(v, 100);
}

pub fn pctFromRaw(comptime T: type, raw: T, min: T, max: T) u8 {
    if (max <= min) return 0;
    const span: i128 = @as(i128, max) - @as(i128, min);
    const off: i128 = std.math.clamp(@as(i128, raw) - @as(i128, min), 0, span);
    const pct: i128 = @divTrunc(off * 100 + @divTrunc(span, 2), span);
    return @intCast(@min(pct, 100));
}

pub const max_half_pct: u16 = 200;
pub const detent_half_pct: u16 = 5;

pub fn snapHalf(half: u16, dir: i8) u16 {
    const h = @min(half, max_half_pct);
    if (dir > 0) {
        const next = (h / detent_half_pct + 1) * detent_half_pct;
        return @min(next, max_half_pct);
    }
    if (h == 0) return 0;
    return ((h - 1) / detent_half_pct) * detent_half_pct;
}

pub fn snapHalfVisible(half: u16, dir: i8, shown: u8) u16 {
    var target = snapHalf(half, dir);
    while (target / 2 == @as(u16, shown) and target != 0 and target != max_half_pct)
        target = snapHalf(target, dir);
    return target;
}

pub fn pctFromSlot(slot_x: u16, slot_w: u16, offset: u16) u8 {
    const base: u32 = @as(u32, offset) -| @as(u32, slot_x);
    const span: u32 = if (slot_w > 1) @as(u32, slot_w - 1) else 1;
    const clamped: u32 = @min(base, span);
    const v: u32 = clamped * 100 / span;
    return @intCast(@min(v, 100));
}

pub fn offsetFromPct(slot_x: u16, slot_w: u16, pct: u8) u16 {
    const x: u32 = slot_x;
    const clamped: u32 = @min(pct, 100);
    const at = x + (@as(u32, slot_w) * clamped + 50) / 100;
    return @intCast(@min(at, @as(u32, std.math.maxInt(u16))));
}

pub fn Ladder(comptime Reading: type) type {
    return struct {
        const Self = @This();

        pub const Backend = struct { read: *const fn () ?Reading, write: *const fn (Reading) bool, secondary: ?*const fn (Reading) bool = null, writable: ?*const fn () bool = null, immediate: bool = false };

        backends: []const Backend,
        active: ?*const Backend = null,
        failures: u8 = 0,
        failed_at_ms: i64 = 0,
        retry_at_ms: i64 = 0,
        retry_ms: i64,
        tolerance: u8 = 1,
        early: ?*const fn (now: i64, failed_at_ms: i64, retry_at_ms: i64) bool = null,

        pub fn reset(self: *Self) void {
            self.active = null;
            self.noteSuccess();
        }

        pub fn latch(self: *Self, backend: *const Backend) void {
            self.active = backend;
            self.noteSuccess();
        }

        pub fn writable(self: *const Self) bool {
            const backend = self.active orelse return false;
            return isWritable(backend);
        }

        pub fn isImmediate(self: *const Self) bool {
            const backend = self.active orelse return false;
            return isWritable(backend) and backend.immediate;
        }

        pub fn read(self: *Self, now: i64) ?Reading {
            if (self.active) |backend| {
                if (backend.read()) |reading| {
                    if (isWritable(backend)) {
                        self.noteSuccess();
                        return reading;
                    }
                    // A display-only latch stays useful, but it must not hide
                    // a writable backend that recovered: retry the ladder on
                    // the same schedule that gives up on a dead module.
                    if (!self.canWalk(now)) return reading;
                    return self.walkRead(now, backend) orelse reading;
                }
                self.active = null;
                return self.walkRead(now, backend);
            }
            if (!self.canWalk(now)) return null;
            return self.walkRead(now, null);
        }

        pub fn write(self: *Self, value: Reading) bool {
            const failed = self.active orelse return false;
            if (isWritable(failed) and failed.write(value)) {
                self.noteSuccess();
                return true;
            }
            self.active = null;
            return self.walkWrite(failed, value);
        }

        pub fn secondary(self: *Self, value: Reading) bool {
            const failed = self.active orelse return false;
            if (isWritable(failed)) {
                // A writable backend without a secondary action is simply
                // inapplicable; keep its latch instead of walking.
                const action = failed.secondary orelse return false;
                if (action(value)) {
                    self.noteSuccess();
                    return true;
                }
            }
            self.active = null;
            return self.walkSecondary(failed);
        }

        fn isWritable(backend: *const Backend) bool {
            if (backend.writable) |pred| return pred();
            return true;
        }

        fn walkRead(self: *Self, now: i64, skip: ?*const Backend) ?Reading {
            var read_only: ?*const Backend = null;
            var read_only_value: ?Reading = null;
            for (self.backends) |*backend| {
                if (skip) |s| if (s == backend) continue;
                const reading = backend.read() orelse continue;
                if (!isWritable(backend)) {
                    if (read_only == null) {
                        read_only = backend;
                        read_only_value = reading;
                    }
                    continue;
                }
                self.active = backend;
                self.noteSuccess();
                return reading;
            }
            if (read_only) |backend| {
                self.active = backend;
                // Display data, not a live writable path: count it as a miss
                // so the retry deadline bounds the search for a replacement.
                self.noteFailure(now);
                return read_only_value;
            }
            self.noteFailure(now);
            return null;
        }

        fn walkWrite(self: *Self, skip: *const Backend, value: Reading) bool {
            for (self.backends) |*backend| {
                if (backend == skip) continue;
                if (!isWritable(backend)) continue;
                _ = backend.read() orelse continue;
                if (backend.write(value)) {
                    self.active = backend;
                    self.noteSuccess();
                    return true;
                }
            }
            return false;
        }

        fn walkSecondary(self: *Self, skip: *const Backend) bool {
            for (self.backends) |*backend| {
                if (backend == skip) continue;
                if (!isWritable(backend)) continue;
                const reading = backend.read() orelse continue;
                const action = backend.secondary orelse continue;
                if (action(reading)) {
                    self.active = backend;
                    self.noteSuccess();
                    return true;
                }
            }
            return false;
        }

        fn noteSuccess(self: *Self) void {
            self.failures = 0;
            self.failed_at_ms = 0;
            self.retry_at_ms = 0;
        }

        fn noteFailure(self: *Self, now: i64) void {
            if (self.failures < std.math.maxInt(u8)) self.failures += 1;
            self.failed_at_ms = now;
            self.retry_at_ms = if (self.failures >= self.tolerance) now + self.retry_ms else 0;
        }

        fn canWalk(self: *Self, now: i64) bool {
            if (self.retry_at_ms == 0 or now >= self.retry_at_ms) return true;
            if (self.early) |early| {
                if (early(now, self.failed_at_ms, self.retry_at_ms)) {
                    self.failures = 0;
                    self.retry_at_ms = 0;
                    return true;
                }
            }
            return false;
        }
    };
}

pub const Throttle = shell.Throttle;

pub fn segmentFor(comptime i: usize) contract.Segment {
    return shell.segmentFor(i);
}

pub const segments: [subs.len]contract.Segment = blk: {
    var out: [subs.len]contract.Segment = undefined;
    for (0..subs.len) |i| out[i] = segmentFor(i);
    break :blk out;
};
