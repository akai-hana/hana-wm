//! Brightness slider sub. Shows the display backlight level and controls it,
//! bound to the slider core's `Sub` contract. This module owns the device's
//! TRUTH -- sysfs discovery, reads, writes, display format -- while the
//! slider core owns the shared render shell, interaction, poll, commit clock.
//!
//! Backends are a generic ladder (`ladder.zig`):
//!   1. kernel sysfs (`/sys/class/backlight/<dev>/brightness` plus
//!      `max_brightness`), one tiny file write when the user may write it;
//!   2. `brightnessctl`, used when sysfs cannot write (EACCES/EPERM/EROFS) or
//!      no sysfs device answers.
//! The ladder latches one backend for every direction: after a denied sysfs
//! write it moves to `brightnessctl` for reads and writes alike, and stays
//! there. When only sysfs can read (no writable backend), the level still
//! displays and interactions no-op (`writable` is false). A total failure is
//! negative-cached by the ladder.
//!
//! Device selection: auto-discovery scans `/sys/class/backlight/*` (accepting
//! sysfs symlinks) and picks the lexicographically smallest device with a
//! positive `max_brightness`. The optional `brightness_device` config pin
//! selects a specific backlight, or -- with a `led:` prefix -- an LED-class
//! device. The pin is read from live config before the first read and any
//! change resets the resolved path.
//!
//! The sysfs I/O helpers take an explicit `base` root ("" = the real `/`),
//! so tests can point them at a fabricated tree.

const std = @import("std");
const core = @import("core");
const bar_config = @import("bar.config");
const slider = @import("slider");
const ladder = @import("bar.ladder");
const drawing = @import("drawing");
const spawn_capture = @import("spawn_capture");

const c = @import("c_libc");

/// Largest device/pin name accepted; a longer pin is ignored and
/// auto-discovery is used instead.
const max_dev_len: usize = 64;

const default_format = "BRT {pct}%";

pub const Class = enum { backlight, leds };

/// Consecutive total failures tolerated before the ladder negative-caches.
const miss_tolerance: u8 = 3;
/// How long an absent module goes unattempted before one more try.
const absent_reprobe_ms: i64 = 30_000;

const Ladder = ladder.Ladder(u8);
const Backend = Ladder.Backend;

/// Owner state: resolved device, pin copy, display value, and whether sysfs
/// has proven itself unwritable (permission-denied / read-only filesystem).
const BrightnessState = struct {
    class: Class = .backlight,
    dev: [max_dev_len]u8 = undefined,
    dev_len: usize = 0,
    pin: [max_dev_len]u8 = undefined,
    pin_len: usize = 0,
    pct: u8 = 0,
    has_value: bool = false,
    sysfs_denied: bool = false,
};
var g: BrightnessState = .{};
/// Test-only sysfs root override ("" => the real `/`).
var test_base: ?[]const u8 = null;

fn fsBase() []const u8 {
    return test_base orelse "";
}

const bt_get_cmd = "brightnessctl get";
const bt_max_cmd = "brightnessctl max";

fn classDir(class: Class) []const u8 {
    return switch (class) {
        .backlight => "backlight",
        .leds => "leds",
    };
}

/// Composes the sysfs attribute path relative to `base` ("" => the real /)
/// into `buf`. Null when it does not fit.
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

/// The device's current level in raw units: prefers the commit node
/// (`brightness`, the value the display follows after a write), falling back
/// to `actual_brightness` (LED-class devices expose only `brightness`).
fn readRawValue(base: []const u8, class: Class, dev: []const u8) ?u32 {
    var p: [std.fs.max_path_bytes]u8 = undefined;
    if (attrPath(&p, base, class, dev, "brightness")) |path| {
        if (readU32File(path)) |v| return v;
    }
    const path = attrPath(&p, base, class, dev, "actual_brightness") orelse return null;
    return readU32File(path);
}

/// Maps a raw level onto the 0-100 scale; null when the device is unusable.
pub fn pctFromRaw(raw: u32, max: u32) ?u8 {
    if (max == 0) return null;
    return slider.pctFromRaw(u32, raw, 0, max);
}

/// Maps a 0-100 percent onto the device's raw scale.
pub fn rawFromPct(pct: u8, max: u32) u32 {
    return slider.rawFromPct(u32, pct, 0, max);
}

/// Reads the normalized 0-100 level of `dev` from the class tree at `base`.
pub fn readPctFrom(base: []const u8, class: Class, dev: []const u8) ?u8 {
    if (dev.len == 0) return null;
    const max = readMaxOf(base, class, dev) orelse return null;
    if (max == 0) return null;
    const raw = readRawValue(base, class, dev) orelse return null;
    return pctFromRaw(raw, max);
}

/// Why a sysfs write did not happen. `denied` is the only outcome that says
/// something about this user's authority on the node; every other failure is
/// transient and must not latch the module read-only.
pub const WriteResult = enum { ok, denied, transient };

/// Maps an errno to the two failure classes. EACCES/EPERM/EROFS mean the
/// kernel refused this user's write; anything else can differ next commit.
pub fn classify(err: std.posix.E) WriteResult {
    return switch (err) {
        .ACCES, .PERM, .ROFS => .denied,
        else => .transient,
    };
}

/// Writes `val` into a sysfs text attribute, reporting ok/denied/transient.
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

/// Applies a normalized 0-100 level straight to the kernel's `brightness`
/// node. Returns false when the write did not happen.
pub fn applyPctTo(base: []const u8, class: Class, dev: []const u8, pct: u8) WriteResult {
    if (dev.len == 0) return .transient;
    const max = readMaxOf(base, class, dev) orelse return .transient;
    if (max == 0) return .transient;
    const raw = rawFromPct(slider.clampPct(pct), max);
    var p: [std.fs.max_path_bytes]u8 = undefined;
    const path = attrPath(&p, base, class, dev, "brightness") orelse return .transient;
    return writeU32File(path, raw);
}

/// Resolves which device to use into `out_dev` and `out_class`. A non-empty
/// `pin` names a backlight device, or an LED-class device when spelled
/// `led:<name>`; if the pin does not resolve, the scan falls back to the
/// lexicographically smallest usable backlight entry (deterministic
/// regardless of readdir order). Null when nothing is usable.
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
    g.dev_len = findDevice(base, g.pin[0..g.pin_len], &g.class, &g.dev) orelse 0;
}

fn sysfsRead() ?u8 {
    if (g.dev_len == 0) discoverDevice(fsBase());
    if (g.dev_len == 0) return null;
    if (readPctFrom(fsBase(), g.class, g.dev[0..g.dev_len])) |p| return p;
    // The device vanished (or its attributes became unreadable); let the next
    // walk re-discover rather than pinning a dead path forever.
    g.dev_len = 0;
    return null;
}

fn sysfsWrite(pct: u8) bool {
    if (g.dev_len == 0) discoverDevice(fsBase());
    if (g.dev_len == 0) return false;
    switch (applyPctTo(fsBase(), g.class, g.dev[0..g.dev_len], pct)) {
        .ok => {
            g.sysfs_denied = false;
            return true;
        },
        .denied => {
            g.sysfs_denied = true;
            return false;
        },
        .transient => return false,
    }
}

fn sysfsWritable() bool {
    return !g.sysfs_denied;
}

/// Reads the level through `brightnessctl` (`get` + `max` both parse and max
/// is positive).
fn brightnessctlRead() ?u8 {
    var buf: [64]u8 = undefined;
    const raw_s = spawn_capture.runOut(bt_get_cmd, &buf);
    if (std.fmt.parseUnsigned(u32, std.mem.trim(u8, raw_s, " \n\r"), 10)) |raw| {
        const max_s = spawn_capture.runOut(bt_max_cmd, &buf);
        return pctFromRaw(
            raw,
            std.fmt.parseUnsigned(u32, std.mem.trim(u8, max_s, " \n\r"), 10) catch return null,
        ) orelse null;
    } else |_| return null;
}

fn brightnessctlWrite(pct: u8) bool {
    var buf: [64]u8 = undefined;
    const cmd = std.fmt.bufPrint(&buf, "brightnessctl set {d}%", .{slider.clampPct(pct)}) catch return false;
    return spawn_capture.runOk(cmd);
}

const backends = [_]Backend{
    .{
        .read = sysfsRead,
        .write = sysfsWrite,
        .writable = sysfsWritable,
        .immediate = true,
    },
    .{
        .read = brightnessctlRead,
        .write = brightnessctlWrite,
        .immediate = false,
    },
};

var chain: Ladder = .{
    .backends = &backends,
    .retry_ms = absent_reprobe_ms,
    .tolerance = miss_tolerance,
};

/// Copies the config's `brightness_device` pin into the owned buffer (config
/// slices are freed on reload). A pin change resets the resolved device,
/// backend latch, denied state, backoff, and display presence so the new pin
/// is probed immediately; an over-long pin is ignored (empty pin).
fn syncPin(pin_opt: ?[]const u8) void {
    const pin = pin_opt orelse "";
    const new_len: usize = if (pin.len > max_dev_len) 0 else pin.len;
    const changed = g.pin_len != new_len or !std.mem.eql(u8, g.pin[0..g.pin_len], pin[0..new_len]);
    if (!changed) return;
    g.pin_len = new_len;
    @memcpy(g.pin[0..g.pin_len], pin[0..g.pin_len]);
    g.dev_len = 0;
    g.sysfs_denied = false;
    g.has_value = false;
    chain.reset();
}

fn syncConfigPin() void {
    if (!core.isReady()) return;
    syncPin(core.getState().config.bar.brightness_device);
}

const ReadOutcome = enum { unchanged, changed, missing };

/// Re-reads the level through the ladder. Once the failure tolerance is
/// exhausted the control counts itself absent (`has_value = false`) rather
/// than leaving a stale interactive reading on screen; a shorter transient
/// miss only drops `writable()` (the latch is cleared by the ladder).
fn pollBrightness() ReadOutcome {
    syncConfigPin();
    const had_value = g.has_value;
    const old_pct = g.pct;
    const pct = chain.read(core.monotonicMs()) orelse {
        if (g.has_value and chain.retry_at_ms != 0) {
            g.has_value = false;
            return .changed;
        }
        return .missing;
    };
    g.pct = pct;
    g.has_value = true;
    return if (!had_value or pct != old_pct) .changed else .unchanged;
}

/// Ladder poll hook: true when the displayed state changed.
fn readBrightness() bool {
    return pollBrightness() == .changed;
}

/// A failed commit leaves any optimistic preview unproven: reconcile with the
/// device when possible, or clear presence when no backend can answer.
fn recoverAfterFailedWrite() void {
    if (pollBrightness() == .missing) g.has_value = false;
}

/// The latency class of one commit: sysfs is microseconds and unthrottled;
/// any spawned fallback passes through the core throttle window.
fn commitCost() slider.CommitCost {
    return if (chain.isImmediate()) .immediate else .rate_limited;
}

/// One-shot apply (press, drag end): commit then re-read so the display
/// follows the device immediately.
fn write(w: slider.Write, v: u8) void {
    const pct = slider.clampPct(v);
    switch (w) {
        .preview => {
            if (chain.writable()) g.pct = pct;
        },
        .commit => {
            if (chain.active != null and !chain.write(pct)) recoverAfterFailedWrite();
        },
        .apply => {
            if (chain.active == null) return;
            if (chain.write(pct)) {
                _ = readBrightness();
            } else {
                recoverAfterFailedWrite();
            }
        },
    }
}

/// Renders the display string into `buf`, substituting every `{pct}`.
fn renderDisplay(config: *const bar_config.Config, pct: u8, buf: []u8) drawing.Label {
    const fmt = config.brightness_format orelse default_format;
    return drawing.renderLineValue(fmt, pct, null, buf);
}

/// Test-only seam: the display state `label` reads is module-private.
pub fn setDisplayForTest(pct: u8) void {
    g.pct = pct;
}

/// Test-only seams: point sysfs I/O at a fabricated tree and drive the pin
/// state machine without an initialized core.
pub fn setBaseForTest(base: ?[]const u8) void {
    test_base = base;
}

pub fn syncPinForTest(pin: ?[]const u8) void {
    syncPin(pin);
}

pub fn resetForTest() void {
    g = .{};
    test_base = null;
    chain.reset();
}

pub fn label(config: *const bar_config.Config, buf: []u8) drawing.Label {
    syncPin(config.brightness_device);
    return renderDisplay(config, g.pct, buf);
}

/// The displayed level, or null while no backlight device has answered.
fn currentLevel() ?u8 {
    return if (g.has_value) g.pct else null;
}

fn writable() bool {
    return chain.writable();
}

pub const sub: slider.Sub = .{
    .name = "brightness",
    .read_interval_ms = 1000,
    .level = currentLevel,
    .writable = writable,
    .read = readBrightness,
    .write = write,
    .commit_cost = commitCost,

    .label = label,
    .probeNaturalWidth = 44,
};
