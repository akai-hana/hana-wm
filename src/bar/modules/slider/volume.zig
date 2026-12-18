//! Volume slider sub: shows the default sink's level and mute state and
//! controls it, bound to the slider core's `Sub` contract. This module owns
//! the sink's TRUTH (backend probe, reads, writes, display format); the
//! slider core owns the shared render shell, interaction, poll and commit
//! clock.
//!
//! Backends are a generic ladder (`ladder.zig`), tried in this order:
//!   1. `pactl`  -- PulseAudio and PipeWire (`pipewire-pulse`).
//!   2. `amixer` -- ALSA, when alsa-utils is installed.
//!   3. `/dev/snd/controlC*` ioctls (`native_alsa.zig`) -- the ALSA floor.
//! The first backend that answers a read is latched; reads, writes and mute
//! toggles all go through that one path. A failed operation drops the latch
//! and walks the ladder again, so a dead daemon or card falls through in
//! every direction. A ladder that found nothing is negative-cached until the
//! slow deadline or a Pulse socket reachability flip.
//!
//! `commit_cost` is per-rung: in-process ioctls are `.immediate`, spawned
//! commands are `.rate_limited` by the slider core's throttle.

const std = @import("std");
const log = std.log.scoped(.volume);
const bar_config = @import("bar.config");
const slider = @import("slider");
const ladder = @import("bar.ladder");
const drawing = @import("drawing");
const spawn_capture = @import("spawn_capture");
const core = @import("core");
const native_alsa = @import("native_alsa");

const c = @import("c_libc");

const default_format = "VOL {pct}%";
const default_muted_format = "MUTE";

pub const reprobe_interval_ms: i64 = 15_000;

pub const Reading = struct { pct: u8, muted: bool };
const Ladder = ladder.Ladder(Reading);
pub const Backend = Ladder.Backend;

/// A backend driven through shell commands. `mute_get` is the command whose
/// output carries the mute state, or empty when `get` already reports it.
fn shellRung(
    comptime get: []const u8,
    comptime mute_get: []const u8,
    comptime muted_token: []const u8,
    comptime set_fmt: []const u8,
    comptime toggle: []const u8,
) Backend {
    return .{
        .read = struct {
            fn f() ?Reading {
                var buf: [1024]u8 = undefined;
                var out = spawn_capture.runOut(get, &buf);
                const pct = parsePercent(out) orelse return null;
                if (mute_get.len != 0) out = spawn_capture.runOut(mute_get, &buf);
                return .{ .pct = pct, .muted = std.mem.indexOf(u8, out, muted_token) != null };
            }
        }.f,
        .write = struct {
            fn f(r: Reading) bool {
                var buf: [64]u8 = undefined;
                const cmd = std.fmt.bufPrint(&buf, set_fmt, .{r.pct}) catch return false;
                return spawn_capture.runOk(cmd);
            }
        }.f,
        .secondary = struct {
            fn f(_: Reading) bool {
                return spawn_capture.runOk(toggle);
            }
        }.f,
    };
}

var alsa: ?native_alsa.Master = null;

fn closeAlsa() void {
    if (alsa) |m| {
        m.close();
        alsa = null;
    }
}

fn alsaRead() ?Reading {
    if (pulseReachable()) {
        closeAlsa();
        return null;
    }
    if (alsa == null) alsa = native_alsa.openMaster();
    const m = alsa orelse return null;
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
    const m = alsa orelse return false;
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
    const m = alsa orelse return false;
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

const alsa_rung: Backend = .{
    .read = alsaRead,
    .write = alsaWrite,
    .secondary = alsaToggle,
    .immediate = true,
};

const rungs = [_]Backend{
    shellRung("pactl get-sink-volume @DEFAULT_SINK@", "pactl get-sink-mute @DEFAULT_SINK@", "Mute: yes", "pactl set-sink-volume @DEFAULT_SINK@ {d}%", "pactl set-sink-mute @DEFAULT_SINK@ toggle"),
    shellRung("amixer get Master", "", "[off]", "amixer set Master {d}%", "amixer set Master toggle"),
    alsa_rung,
};

var g: struct {
    pct: u8 = 0,
    muted: bool = false,
    has_value: bool = false,
    warned: bool = false,
    write_warned: bool = false,
    recheck_at_ms: i64 = 0,
    reachable: ?bool = null,
} = .{};

pub const Probe = struct { walk: bool };

/// Pure re-probe policy: whether a failed ladder is walked again now, given
/// the failure time, recheck window, and Pulse reachability observation.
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

/// Checks a `PULSE_SERVER` list entry-by-entry. A `unix:` path (or a bare
/// path) is probed for its socket node; abstract sockets and non-unix
/// transports cannot be checked cheaply and count as reachable so a custom
/// server still suppresses the raw-ALSA fallback.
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

/// Early-walk hook for the ladder: re-ask reachability only inside the
/// recheck window, and let the pure policy decide whether a flip grants a
/// walk before the slow retry deadline.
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

var chain: Ladder = .{
    .backends = &rungs,
    .retry_ms = reprobe_interval_ms,
    .tolerance = 1,
    .early = pulseEarly,
};

/// First `%` numeric token in `out`, clamped to 100. Accepts decimals by
/// truncating the fractional part and saturates values above 100.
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

/// Stores a fresh reading; true when what the bar shows changed.
fn accept(r: Reading) bool {
    const changed = !g.has_value or g.pct != r.pct or g.muted != r.muted;
    g.pct = r.pct;
    g.muted = r.muted;
    g.has_value = true;
    g.warned = false;
    return changed;
}

fn readVolume() bool {
    const reading = chain.read(core.monotonicMs()) orelse {
        if (!g.warned) log.warn(
            "volume: no usable backend (pactl, amixer and /dev/snd/controlC* all failed); {s}",
            .{if (g.has_value) "clearing the reading" else "showing MUTE"},
        );
        g.warned = true;
        if (g.has_value and chain.retry_at_ms != 0) {
            g.has_value = false;
            return true;
        }
        return false;
    };
    return accept(reading);
}

fn commitCost() slider.CommitCost {
    return if (chain.isImmediate()) .immediate else .rate_limited;
}

/// `.preview` moves only the display, `.commit` only the sink, `.apply` both.
/// With no backend there is no sink to write, so nothing moves: the display
/// must never show a level the sink did not accept.
fn write(w: slider.Write, v: u8) void {
    const pct = slider.clampPct(v);
    if (w == .preview) {
        if (chain.writable()) g.pct = pct;
        return;
    }
    const had_active = chain.active != null;
    const ok = chain.write(.{ .pct = pct, .muted = g.muted });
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
    if (!readVolume() and chain.active == null and g.has_value) g.has_value = false;
}

fn toggleMute() void {
    if (chain.active == null) return;
    const ok = chain.secondary(.{ .pct = g.pct, .muted = g.muted });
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

/// Test-only: swaps the rung table so write/toggle failure and fallback paths
/// can run against scripted backends instead of spawning pactl/amixer.
pub fn setRungsForTest(backends: []const Backend) void {
    chain.reset();
    chain.backends = backends;
}

pub fn restoreRungsForTest() void {
    chain.reset();
    chain.backends = &rungs;
    g = .{};
}

/// Latches a backend that writes nothing, so `write`/`commit_cost` can be
/// driven without a mixer; null unlatches.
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
    if (immediate) |i| {
        chain.latch(if (i) &Stub.imm else &Stub.lazy);
    } else {
        chain.reset();
    }
}

fn currentLevel() ?u8 {
    return if (g.has_value) g.pct else null;
}

fn writable() bool {
    return chain.writable();
}

fn readIntervalMsFromConfig() i64 {
    return core.getState().config.bar.volume_read_interval_ms;
}

pub const sub: slider.Sub = .{
    .name = "volume",
    .read_interval_ms = 5000,
    .read_interval_ms_of = readIntervalMsFromConfig,
    .level = currentLevel,
    .writable = writable,
    .read = readVolume,
    .write = write,
    .commit_cost = commitCost,
    .label = label,
    .secondary = toggleMute,
    .probeNaturalWidth = 56,
};
