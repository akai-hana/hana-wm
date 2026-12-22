//! Volume slider sub: shows and controls the default sink's level and mute state, preferring native ALSA and falling back to shell tools.

const std = @import("std");
const log = std.log.scoped(.volume);
const bar_config = @import("bar.config");
const slider = @import("slider");
const shell = @import("shell");
const drawing = @import("drawing");
const core = @import("core");
const native_alsa = @import("native_alsa");

const c = @import("c_libc");

const default_format = "VOL {pct}%";
const default_muted_format = "MUTE";

pub const reprobe_interval_ms: i64 = 15_000;

pub const Reading = struct { pct: u8, muted: bool };
const Ladder = slider.Ladder(Reading);
pub const Backend = Ladder.Backend;

fn shellRung(comptime get: []const u8, comptime mute_get: []const u8, comptime muted_token: []const u8, comptime set_fmt: []const u8, comptime toggle: []const u8) Backend {
    return .{ .read = struct {
        fn f() ?Reading {
            var buf: [1024]u8 = undefined;
            var out = shell.runOut(get, &buf);
            const pct = parsePercent(out) orelse return null;
            if (mute_get.len != 0) out = shell.runOut(mute_get, &buf);
            return .{ .pct = pct, .muted = std.mem.indexOf(u8, out, muted_token) != null };
        }
    }.f, .write = struct {
        fn f(r: Reading) bool {
            var buf: [64]u8 = undefined;
            const cmd = std.fmt.bufPrint(&buf, set_fmt, .{r.pct}) catch return false;
            return shell.runOk(cmd);
        }
    }.f, .secondary = struct {
        fn f(_: Reading) bool {
            return shell.runOk(toggle);
        }
    }.f };
}

fn closeAlsa() void {
    if (g.alsa) |m| {
        m.close();
        g.alsa = null;
    }
}

fn alsaRead() ?Reading {
    if (pulseReachable()) {
        closeAlsa();
        return null;
    }
    if (g.alsa == null) g.alsa = native_alsa.openMaster();
    const m = g.alsa orelse return null;
    const pct = m.readVolumePct() orelse {
        closeAlsa();
        return null;
    };
    const has_switch = m.switch_numid != 0 and m.switch_count != 0;
    const muted = if (has_switch) (m.readMuted() orelse {
        closeAlsa();
        return null;
    }) else false;
    return .{ .pct = pct, .muted = muted };
}

fn alsaWrite(r: Reading) bool {
    if (pulseReachable()) {
        closeAlsa();
        return false;
    }
    const m = g.alsa orelse return false;
    if (!m.setVolumePct(r.pct)) {
        closeAlsa();
        return false;
    }
    return true;
}

fn alsaToggle(_: Reading) bool {
    if (pulseReachable()) {
        closeAlsa();
        return false;
    }
    const m = g.alsa orelse return false;
    if (m.switch_numid == 0 or m.switch_count == 0) return false;
    const muted = m.readMuted() orelse {
        closeAlsa();
        return false;
    };
    if (!m.setMuted(!muted)) {
        closeAlsa();
        return false;
    }
    return true;
}

const alsa_rung: Backend = .{ .read = alsaRead, .write = alsaWrite, .secondary = alsaToggle, .immediate = true };

const rungs = [_]Backend{ shellRung("pactl get-sink-volume @DEFAULT_SINK@", "pactl get-sink-mute @DEFAULT_SINK@", "Mute: yes", "pactl set-sink-volume @DEFAULT_SINK@ {d}%", "pactl set-sink-mute @DEFAULT_SINK@ toggle"), shellRung("amixer get Master", "", "[off]", "amixer set Master {d}%", "amixer set Master toggle"), alsa_rung };

const State = struct {
    alsa: ?native_alsa.Master = null,
    pct: u8 = 0,
    muted: bool = false,
    has_value: bool = false,
    warned: bool = false,
    write_warned: bool = false,
    recheck_at_ms: i64 = 0,
    reachable: ?bool = null,
    chain: Ladder = .{ .backends = &rungs, .retry_ms = reprobe_interval_ms, .tolerance = 1, .early = pulseEarly },
};
var g: State = .{};

pub const Probe = struct { walk: bool };

pub fn probeDecision(now: i64, failed_at_ms: ?i64, recheck_at_ms: i64, last_reachable: ?bool, reachable: bool) Probe {
    const failed_at = failed_at_ms orelse return .{ .walk = true };
    if (now -| failed_at >= reprobe_interval_ms) return .{ .walk = true };
    if (now >= recheck_at_ms) return .{ .walk = last_reachable != reachable };
    return .{ .walk = false };
}

fn pulseReachable() bool {
    if (c.getenv("PULSE_SERVER")) |raw| {
        const server = std.mem.span(raw);
        if (server.len != 0) return pulseServerReachable(server);
    }
    var rt: [64]u8 = undefined;
    var path: [256]u8 = undefined;
    const dir = if (c.getenv("XDG_RUNTIME_DIR")) |e| std.mem.span(e) else std.fmt.bufPrint(&rt, "/run/user/{d}", .{c.getuid()}) catch return false;
    const p = std.fmt.bufPrintSentinel(&path, "{s}/pulse/native", .{dir}, 0) catch return false;
    return c.access(p, c.F_OK) == 0;
}

pub fn pulseServerReachable(server: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, server, " \t\r\n");
    while (it.next()) |entry| {
        var path = entry;
        if (std.mem.startsWith(u8, entry, "unix:")) {
            path = entry["unix:".len..];
        } else if (std.mem.indexOfScalar(u8, entry, ':') != null) {
            return true;
        }
        if (path.len == 0) continue;
        if (path[0] == '@') return true;
        var buf: [256]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch continue;
        if (c.access(p, c.F_OK) == 0) return true;
    }
    return false;
}

fn pulseEarly(now: i64, failed_at_ms: i64, _: i64) bool {
    if (g.reachable == null) {
        g.reachable = pulseReachable();
        g.recheck_at_ms = now + reprobe_interval_ms;
        return false;
    }
    if (now < g.recheck_at_ms) return false;
    const reachable = pulseReachable();
    const walk = probeDecision(now, failed_at_ms, g.recheck_at_ms, g.reachable, reachable).walk;
    g.recheck_at_ms = now + reprobe_interval_ms;
    g.reachable = reachable;
    return walk;
}

pub fn parsePercent(out: []const u8) ?u8 {
    for (out, 0..) |ch, i| {
        if (ch != '%') continue;
        var start = i;
        while (start > 0 and (std.ascii.isDigit(out[start - 1]) or out[start - 1] == '.')) start -= 1;
        if (start == i) continue;
        var token = out[start..i];
        if (std.mem.indexOfScalar(u8, token, '.')) |dot| token = token[0..dot];
        if (token.len == 0) continue;
        const v = std.fmt.parseUnsigned(u32, token, 10) catch continue;
        return @intCast(@min(v, 100));
    }
    return null;
}

fn accept(r: Reading) bool {
    const changed = !g.has_value or g.pct != r.pct or g.muted != r.muted;
    g.pct = r.pct;
    g.muted = r.muted;
    g.has_value = true;
    g.warned = false;
    return changed;
}

fn readVolume() bool {
    const reading = g.chain.read(core.monotonicMs()) orelse {
        if (!g.warned) log.warn("volume: no usable backend (pactl, amixer and /dev/snd/controlC* all failed); {s}", .{if (g.has_value) "clearing the reading" else "showing MUTE"});
        g.warned = true;
        if (g.has_value and g.chain.retry_at_ms != 0) {
            g.has_value = false;
            return true;
        }
        return false;
    };
    return accept(reading);
}

fn commitCost() slider.CommitCost {
    return if (g.chain.isImmediate()) .immediate else .rate_limited;
}

fn write(w: slider.Write, v: u8) void {
    const pct = slider.clampPct(v);
    if (w == .preview) {
        if (g.chain.writable()) g.pct = pct;
        return;
    }
    const had_active = g.chain.active != null;
    const ok = g.chain.write(.{ .pct = pct, .muted = g.muted });
    if (ok) {
        g.write_warned = false;
        if (w == .apply) g.pct = pct;
        return;
    }
    if (!had_active) return;
    if (!g.write_warned) {
        log.warn("volume: write failed; re-reading the sink", .{});
        g.write_warned = true;
    }
    // A failed write never accepted the optimistic value: re-read the real
    // sink, or clear presence when the ladder cannot answer.
    if (!readVolume() and g.chain.active == null and g.has_value) g.has_value = false;
}

fn toggleMute() void {
    if (g.chain.active == null) return;
    const ok = g.chain.secondary(.{ .pct = g.pct, .muted = g.muted });
    if (ok) {
        g.write_warned = false;
    } else if (!g.write_warned) {
        log.warn("volume: mute toggle failed; re-reading the sink", .{});
        g.write_warned = true;
    }
    // Re-read whether the toggle succeeded or fell through, so the display
    // follows the sink and clears presence if no backend answers.
    _ = readVolume();
}

pub fn label(config: *const bar_config.Config, buf: []u8) drawing.Label {
    const muted = g.muted or !g.has_value;
    const fmt = if (muted)
        (config.volume_muted_format orelse default_muted_format)
    else
        (config.volume_format orelse default_format);
    return drawing.renderLineValue(fmt, g.pct, if (muted) "mute" else "unmute", buf);
}

pub fn setDisplayForTest(pct: u8, muted: bool) void {
    g.pct = pct;
    g.muted = muted;
    g.has_value = true;
}

pub fn clearValueForTest() void {
    g.has_value = false;
}

pub fn setRungsForTest(backends: []const Backend) void {
    g.chain.reset();
    g.chain.backends = backends;
}

pub fn restoreRungsForTest() void {
    closeAlsa();
    g = .{};
}

pub fn latchStubForTest(immediate: ?bool) void {
    const Stub = struct {
        fn stubRead() ?Reading {
            return null;
        }
        fn stubWrite(_: Reading) bool {
            return true;
        }
        fn stubSecondary(_: Reading) bool {
            return true;
        }
        const imm: Backend = .{ .read = stubRead, .write = stubWrite, .secondary = stubSecondary, .immediate = true };
        const lazy: Backend = .{ .read = stubRead, .write = stubWrite, .secondary = stubSecondary };
    };
    if (immediate) |i| g.chain.latch(if (i) &Stub.imm else &Stub.lazy) else g.chain.reset();
}

fn currentLevel() ?u8 {
    return if (g.has_value) g.pct else null;
}

fn writable() bool {
    return g.chain.writable();
}

fn readIntervalMsFromConfig() i64 {
    return core.getState().config.bar.volume_read_interval_ms;
}

pub const sub: slider.Sub = .{ .name = "volume", .read_interval_ms = 5000, .read_interval_ms_of = readIntervalMsFromConfig, .level = currentLevel, .writable = writable, .read = readVolume, .write = write, .commit_cost = commitCost, .label = label, .secondary = toggleMute, .probeNaturalWidth = 56 };
