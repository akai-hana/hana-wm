//! Brightness slider sub: shows and controls the display backlight level, preferring sysfs writes and falling back to `brightnessctl`.

const std = @import("std");
const core = @import("core");
const bar_config = @import("bar.config");
const slider = @import("slider");
const shell = @import("shell");
const drawing = @import("drawing");

const c = @import("c_libc");

const max_dev_len: usize = 64;

const default_format = "BRT {pct}%";

pub const Class = enum { backlight, leds };

const miss_tolerance: u8 = 3;
const absent_reprobe_ms: i64 = 30_000;

const Ladder = slider.Ladder(u8);
const Backend = Ladder.Backend;

const State = struct {
    class: Class = .backlight,
    dev: [max_dev_len]u8 = undefined,
    dev_len: usize = 0,
    pin: [max_dev_len]u8 = undefined,
    pin_len: usize = 0,
    pct: u8 = 0,
    has_value: bool = false,
    sysfs_denied: bool = false,
    test_base: ?[]const u8 = null,
    chain: Ladder = .{ .backends = &backends, .retry_ms = absent_reprobe_ms, .tolerance = miss_tolerance },
};
var brightnessState: State = .{};

fn fsBase() []const u8 {
    return brightnessState.test_base orelse "";
}

const bt_get_cmd = "brightnessctl get";
const bt_max_cmd = "brightnessctl max";

fn classDir(class: Class) []const u8 {
    return switch (class) {
        .backlight => "backlight",
        .leds => "leds",
    };
}

fn attrPath(buf: []u8, base: []const u8, class: Class, dev: []const u8, comptime attr: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/class/{s}/{s}/{s}", .{ base, classDir(class), dev, attr }) catch null;
}

fn readU32File(path: []const u8) ?u32 {
    const io = std.Options.debug_io;
    var buf: [32]u8 = undefined;
    const f = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer f.close(io);
    const n = f.readPositionalAll(io, &buf, 0) catch return null;
    const txt = std.mem.trim(u8, buf[0..n], " \n\r");
    return std.fmt.parseUnsigned(u32, txt, 10) catch null;
}

fn readMaxOf(base: []const u8, class: Class, dev: []const u8) ?u32 {
    var p: [std.fs.max_path_bytes]u8 = undefined;
    const path = attrPath(&p, base, class, dev, "max_brightness") orelse return null;
    return readU32File(path);
}

fn readRawValue(base: []const u8, class: Class, dev: []const u8) ?u32 {
    var p: [std.fs.max_path_bytes]u8 = undefined;
    if (attrPath(&p, base, class, dev, "brightness")) |path| {
        if (readU32File(path)) |v| return v;
    }
    const path = attrPath(&p, base, class, dev, "actual_brightness") orelse return null;
    return readU32File(path);
}

pub fn pctFromRaw(raw: u32, max: u32) ?u8 {
    if (max == 0) return null;
    return slider.pctFromRaw(u32, raw, 0, max);
}

pub fn rawFromPct(pct: u8, max: u32) u32 {
    return slider.rawFromPct(u32, pct, 0, max);
}

pub fn readPctFrom(base: []const u8, class: Class, dev: []const u8) ?u8 {
    if (dev.len == 0) return null;
    const max = readMaxOf(base, class, dev) orelse return null;
    if (max == 0) return null;
    const raw = readRawValue(base, class, dev) orelse return null;
    return pctFromRaw(raw, max);
}

pub const WriteResult = enum { ok, denied, transient };

pub fn classify(err: std.posix.E) WriteResult {
    return switch (err) {
        .ACCES, .PERM, .ROFS => .denied,
        else => .transient,
    };
}

fn writeU32File(path: []const u8, val: u32) WriteResult {
    var pz: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= pz.len) return .transient;
    @memcpy(pz[0..path.len], path);
    pz[path.len] = 0;
    var vbuf: [16]u8 = undefined;
    const txt = std.fmt.bufPrint(&vbuf, "{d}", .{val}) catch return .transient;
    const fd = c.open(&pz, c.O_WRONLY | c.O_TRUNC | c.O_CLOEXEC);
    if (fd < 0) return classify(std.posix.errno(fd));
    defer _ = c.close(fd);
    var off: usize = 0;
    while (off < txt.len) {
        const n = c.write(fd, txt.ptr + off, txt.len - off);
        if (n < 0) {
            const err = std.posix.errno(n);
            if (err == .INTR) continue;
            return classify(err);
        }
        if (n == 0) return .transient;
        off += @intCast(n);
    }
    return .ok;
}

pub fn applyPctTo(base: []const u8, class: Class, dev: []const u8, pct: u8) WriteResult {
    if (dev.len == 0) return .transient;
    const max = readMaxOf(base, class, dev) orelse return .transient;
    if (max == 0) return .transient;
    const raw = rawFromPct(slider.clampPct(pct), max);
    var p: [std.fs.max_path_bytes]u8 = undefined;
    const path = attrPath(&p, base, class, dev, "brightness") orelse return .transient;
    return writeU32File(path, raw);
}

pub fn findDevice(base: []const u8, pin: []const u8, out_class: *Class, out_dev: []u8) ?usize {
    const limit = @min(max_dev_len, out_dev.len);
    if (pin.len != 0) {
        var class: Class = .backlight;
        var dev: []const u8 = pin;
        if (std.mem.startsWith(u8, dev, "led:")) {
            class = .leds;
            dev = dev[4..];
        }
        if (dev.len != 0 and dev.len <= limit) {
            if (readMaxOf(base, class, dev)) |max| if (max != 0) {
                @memcpy(out_dev[0..dev.len], dev);
                out_class.* = class;
                return dev.len;
            };
        }
    }

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "{s}/class/backlight", .{base}) catch return null;
    const io = std.Options.debug_io;
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var best: [max_dev_len]u8 = undefined;
    var best_len: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        // sysfs class entries are symlinks; fabricated test trees may use
        // directories. Validate by reading max_brightness, not by dirent kind.
        if (e.name.len == 0 or e.name.len > limit) continue;
        if (e.name[0] == '.') continue;
        const max = readMaxOf(base, .backlight, e.name) orelse continue;
        if (max == 0) continue;
        if (best_len == 0 or std.mem.lessThan(u8, e.name, best[0..best_len])) {
            @memcpy(best[0..e.name.len], e.name);
            best_len = e.name.len;
        }
    }
    if (best_len == 0) return null;
    @memcpy(out_dev[0..best_len], best[0..best_len]);
    out_class.* = .backlight;
    return best_len;
}

fn discoverDevice(base: []const u8) void {
    brightnessState.dev_len = findDevice(base, brightnessState.pin[0..brightnessState.pin_len], &brightnessState.class, &brightnessState.dev) orelse 0;
}

fn sysfsRead() ?u8 {
    if (brightnessState.dev_len == 0) discoverDevice(fsBase());
    if (brightnessState.dev_len == 0) return null;
    if (readPctFrom(fsBase(), brightnessState.class, brightnessState.dev[0..brightnessState.dev_len])) |p| return p;
    // The device vanished (or its attributes became unreadable); let the next
    // walk re-discover rather than pinning a dead path forever.
    brightnessState.dev_len = 0;
    return null;
}

fn sysfsWrite(pct: u8) bool {
    if (brightnessState.dev_len == 0) discoverDevice(fsBase());
    if (brightnessState.dev_len == 0) return false;
    switch (applyPctTo(fsBase(), brightnessState.class, brightnessState.dev[0..brightnessState.dev_len], pct)) {
        .ok => {
            brightnessState.sysfs_denied = false;
            return true;
        },
        .denied => {
            brightnessState.sysfs_denied = true;
            return false;
        },
        .transient => return false,
    }
}

fn sysfsWritable() bool {
    return !brightnessState.sysfs_denied;
}

fn brightnessctlRead() ?u8 {
    var buf: [64]u8 = undefined;
    const raw_s = shell.runOut(bt_get_cmd, &buf);
    if (std.fmt.parseUnsigned(u32, std.mem.trim(u8, raw_s, " \n\r"), 10)) |raw| {
        const max_s = shell.runOut(bt_max_cmd, &buf);
        return pctFromRaw(raw, std.fmt.parseUnsigned(u32, std.mem.trim(u8, max_s, " \n\r"), 10) catch return null) orelse null;
    } else |_| return null;
}

fn brightnessctlWrite(pct: u8) bool {
    var buf: [64]u8 = undefined;
    const cmd = std.fmt.bufPrint(&buf, "brightnessctl set {d}%", .{slider.clampPct(pct)}) catch return false;
    return shell.runOk(cmd);
}

const backends = [_]Backend{ .{ .read = sysfsRead, .write = sysfsWrite, .writable = sysfsWritable, .immediate = true }, .{ .read = brightnessctlRead, .write = brightnessctlWrite, .immediate = false } };

fn syncPin(pin_opt: ?[]const u8) void {
    const pin = pin_opt orelse "";
    const new_len: usize = if (pin.len > max_dev_len) 0 else pin.len;
    const changed = brightnessState.pin_len != new_len or !std.mem.eql(u8, brightnessState.pin[0..brightnessState.pin_len], pin[0..new_len]);
    if (!changed) return;
    brightnessState.pin_len = new_len;
    @memcpy(brightnessState.pin[0..brightnessState.pin_len], pin[0..brightnessState.pin_len]);
    brightnessState.dev_len = 0;
    brightnessState.sysfs_denied = false;
    brightnessState.has_value = false;
    brightnessState.chain.reset();
}

fn syncConfigPin() void {
    if (!core.isReady()) return;
    syncPin(core.getState().config.bar.brightness_device);
}

const ReadOutcome = enum { unchanged, changed, missing };

fn pollBrightness() ReadOutcome {
    syncConfigPin();
    const had_value = brightnessState.has_value;
    const old_pct = brightnessState.pct;
    const pct = brightnessState.chain.read(core.monotonicMs()) orelse {
        if (brightnessState.has_value and brightnessState.chain.retry_at_ms != 0) {
            brightnessState.has_value = false;
            return .changed;
        }
        return .missing;
    };
    brightnessState.pct = pct;
    brightnessState.has_value = true;
    return if (!had_value or pct != old_pct) .changed else .unchanged;
}

fn readBrightness() bool {
    return pollBrightness() == .changed;
}

fn recoverAfterFailedWrite() void {
    if (pollBrightness() == .missing) brightnessState.has_value = false;
}

fn commitCost() slider.CommitCost {
    return if (brightnessState.chain.isImmediate()) .immediate else .rate_limited;
}

fn write(w: slider.Write, v: u8) void {
    const pct = slider.clampPct(v);
    switch (w) {
        .preview => {
            if (brightnessState.chain.writable()) brightnessState.pct = pct;
        },
        .commit => {
            if (brightnessState.chain.active != null and !brightnessState.chain.write(pct)) recoverAfterFailedWrite();
        },
        .apply => {
            if (brightnessState.chain.active == null) return;
            if (brightnessState.chain.write(pct)) _ = readBrightness() else recoverAfterFailedWrite();
        },
    }
}

fn renderDisplay(config: *const bar_config.Config, pct: u8, buf: []u8) drawing.Label {
    const fmt = config.brightness_format orelse default_format;
    return drawing.renderLineValue(fmt, pct, null, buf);
}

pub fn setDisplayForTest(pct: u8) void {
    brightnessState.pct = pct;
}

pub fn setBaseForTest(base: ?[]const u8) void {
    brightnessState.test_base = base;
}

pub fn syncPinForTest(pin: ?[]const u8) void {
    syncPin(pin);
}

pub fn resetForTest() void {
    brightnessState = .{};
}

pub fn label(config: *const bar_config.Config, buf: []u8) drawing.Label {
    syncPin(config.brightness_device);
    return renderDisplay(config, brightnessState.pct, buf);
}

fn currentLevel() ?u8 {
    return if (brightnessState.has_value) brightnessState.pct else null;
}

fn writable() bool {
    return brightnessState.chain.writable();
}

pub const sub: slider.Sub = .{ .name = "brightness", .read_interval_ms = 1000, .level = currentLevel, .writable = writable, .read = readBrightness, .write = write, .commit_cost = commitCost, .label = label, .probeNaturalWidth = 44 };
