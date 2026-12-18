//! Unit tests for the volume slider sub.
//!
//! The pure helpers (the re-probe / negative-cache decision logic, plus
//! `parsePercent`/`label`) are `pub` and tested HERE: the `zig build test`
//! harness executes test blocks in the test root only, so an inline test in
//! an imported module is never even analyzed.
//!
//! `label` reads module-private display state, set up through the explicit
//! `setDisplayForTest` seam.

// build-gate: volume

const std = @import("std");
const volume = @import("bar.volume");
const drawing = @import("drawing");
const bar_config = @import("bar.config");

const Probe = volume.Probe;
const reprobe_interval_ms = volume.reprobe_interval_ms;
const probeDecision = volume.probeDecision;

const no = Probe{ .walk = false };
const yes = Probe{ .walk = true };
const flip = Probe{ .walk = true };

/// The span form: `Label` carries `value_start`/`value_len` rather than a
/// subslice, so assertions spell the comparison out.
fn valueSpan(l: drawing.Label) []const u8 {
    return l.text[l.value_start..][0..l.value_len];
}

test "probeDecision: a ladder that never ran is walked immediately" {
    // "Unchanged" is only evidence once there is a previous observation. With
    // no failure recorded, an unchanged reachability must NOT suppress the
    // walk, or a machine whose first poll finds nothing would never resolve.
    try std.testing.expectEqual(yes, probeDecision(0, null, 0, null, false));
    try std.testing.expectEqual(yes, probeDecision(50_000, null, 0, false, false));
    try std.testing.expectEqual(yes, probeDecision(50_000, null, 0, false, true));
}

test "probeDecision: a recorded failure is cached, not re-walked per poll" {
    const t0 = 100_000;
    // Straight after the failure, and for the whole cache window, the ladder
    // must not run. This is the backend-latch saving: three popens per poll, per press
    // and per right-click, against a dead daemon.
    try std.testing.expectEqual(no, probeDecision(t0 + 1, t0, t0 + 2, false, false));
    try std.testing.expectEqual(no, probeDecision(t0 + 5_000, t0, t0 + 6_000, false, false));
    // Cached even when the daemon now looks reachable: the point of a negative
    // cache is that it is consulted before the recheck, not after.
    try std.testing.expectEqual(no, probeDecision(t0 + 1, t0, t0 + 2, false, true));
}

test "probeDecision: the slow deadline retries on its own" {
    const t0 = 100_000;
    // Deadline reached, daemon still unreachable: retry anyway, so a daemon
    // that came back without changing reachability is not lost forever. But do
    // NOT forget the native probe -- the deadline is a retry, not a new clue.
    try std.testing.expectEqual(yes, probeDecision(t0 + reprobe_interval_ms, t0, t0 + 2, false, false));
    // Saturating subtraction: a clock that reads earlier than the failure must
    // not underflow into a spurious retry storm.
    try std.testing.expectEqual(no, probeDecision(0, t0, t0 + 2, false, false));
}

test "probeDecision: a reachability FLIP is the re-probe trigger" {
    const t0 = 100_000;
    // Recheck window open, daemon now reachable where it was not: walk AND
    // forget the native probe. This is what finds a daemon started after the
    // machine was written off, and what lets the native attach be retried.
    try std.testing.expectEqual(flip, probeDecision(t0 + 1, t0, t0, false, true));
    // Recheck window open, daemon now gone where it was there: also walk, so
    // the latch is dropped rather than kept against a daemon that died.
    try std.testing.expectEqual(flip, probeDecision(t0 + 1, t0, t0, true, false));
    // Recheck window open, answer UNCHANGED: ask again but do not walk and do
    // not forget the native probe. Re-asking is cheap; re-walking is not.
    try std.testing.expectEqual(no, probeDecision(t0 + 1, t0, t0, false, false));
    // No prior observation: the first recheck after a failure has nothing to
    // compare against, so it gets the one probe.
    try std.testing.expectEqual(flip, probeDecision(t0 + 1, t0, t0, null, false));
    // Outside the recheck window the daemon is not asked at all, so a flip
    // there must be ignored rather than acted on.
    try std.testing.expectEqual(no, probeDecision(t0 + 1, t0, t0 + 2, false, true));
    // Exactly on the deadline, and exactly on the window edge: both inclusive,
    // so neither trigger can be skipped by an off-by-one.
    try std.testing.expectEqual(yes, probeDecision(t0 + reprobe_interval_ms, t0, t0 + reprobe_interval_ms, false, false));
    try std.testing.expectEqual(flip, probeDecision(t0, t0, t0, true, false));
}

test "write: with no backend nothing moves the display" {
    volume.latchStubForTest(null);
    volume.setDisplayForTest(7, false);
    try std.testing.expect(!volume.sub.writable());
    volume.sub.write(.preview, 40);
    volume.sub.write(.apply, 40);
    try std.testing.expectEqual(@as(?u8, 7), volume.sub.level.?());
}

test "write: preview and apply move the display (clamped), commit does not" {
    volume.latchStubForTest(false);
    defer volume.latchStubForTest(null);
    volume.setDisplayForTest(7, false);
    volume.sub.write(.commit, 40);
    try std.testing.expectEqual(@as(?u8, 7), volume.sub.level.?());
    volume.sub.write(.preview, 40);
    try std.testing.expectEqual(@as(?u8, 40), volume.sub.level.?());
    volume.sub.write(.apply, 255);
    try std.testing.expectEqual(@as(?u8, 100), volume.sub.level.?());
}

test "commit_cost follows the latched backend" {
    volume.latchStubForTest(null);
    try std.testing.expectEqual(volume.sub.commit_cost(), .rate_limited);
    volume.latchStubForTest(true);
    defer volume.latchStubForTest(null);
    try std.testing.expectEqual(volume.sub.commit_cost(), .immediate);
}

test "parsePercent extracts first N%" {
    try std.testing.expectEqual(@as(?u8, 42), volume.parsePercent("Volume: 123456 / 42% / 6,56 dB"));
    try std.testing.expectEqual(@as(?u8, 100), volume.parsePercent("Mono: Playback 65536 [100%] [on]"));
    try std.testing.expectEqual(@as(?u8, 7), volume.parsePercent("vol 7%"));
    try std.testing.expectEqual(@as(?u8, null), volume.parsePercent("no percent here"));
    try std.testing.expectEqual(@as(?u8, null), volume.parsePercent(""));
}

test "PULSE_SERVER unix paths are probed and non-unix transports count as reachable" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "native", .data = "" });
    var base: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &base);
    const path = base[0..path_len];

    var spec_buf: [512]u8 = undefined;
    const unix_spec = try std.fmt.bufPrint(&spec_buf, "unix:{s}", .{path});
    try std.testing.expect(volume.pulseServerReachable(unix_spec));
    try std.testing.expect(volume.pulseServerReachable(path));
    try std.testing.expect(volume.pulseServerReachable("unix:@abstract"));
    try std.testing.expect(volume.pulseServerReachable("tcp:192.0.2.1:4713"));
    try std.testing.expect(!volume.pulseServerReachable("unix:/nonexistent/pulse/native"));
    try std.testing.expect(!volume.pulseServerReachable("unix:"));
    try std.testing.expect(!volume.pulseServerReachable(""));

    const list_spec = try std.fmt.bufPrint(&spec_buf, "unix:/nonexistent unix:{s}", .{path});
    try std.testing.expect(volume.pulseServerReachable(list_spec));
}

test "parsePercent accepts values above 255 and truncates decimals" {
    try std.testing.expectEqual(@as(?u8, 100), volume.parsePercent("vol 500%"));
    try std.testing.expectEqual(@as(?u8, 100), volume.parsePercent("vol 300%"));
    try std.testing.expectEqual(@as(?u8, 100), volume.parsePercent("65536%"));
    try std.testing.expectEqual(@as(?u8, 100), volume.parsePercent("100.0%"));
    try std.testing.expectEqual(@as(?u8, 42), volume.parsePercent("Volume: 42.5%"));
    try std.testing.expectEqual(@as(?u8, 0), volume.parsePercent("0.9%"));
    try std.testing.expectEqual(@as(?u8, 12), volume.parsePercent("volume 12% extra 40%"));
    try std.testing.expectEqual(@as(?u8, 50), volume.parsePercent("% 50%"));
    try std.testing.expectEqual(@as(?u8, null), volume.parsePercent("%"));
    try std.testing.expectEqual(@as(?u8, null), volume.parsePercent("..%"));
}

test "write: a latched stub makes the control writable" {
    volume.latchStubForTest(false);
    defer volume.latchStubForTest(null);
    try std.testing.expect(volume.sub.writable());
}

var scripted_read: ?volume.Reading = null;
var scripted_write_ok: bool = false;
var scripted_secondary_ok: bool = true;

fn scriptedRead() ?volume.Reading {
    return scripted_read;
}
fn scriptedWrite(_: volume.Reading) bool {
    return scripted_write_ok;
}
fn scriptedSecondary(_: volume.Reading) bool {
    return scripted_secondary_ok;
}

test "a failed write re-reads the sink and never leaves the optimistic level" {
    scripted_read = .{ .pct = 10, .muted = false };
    scripted_write_ok = false;
    scripted_secondary_ok = true;
    const scripted = [_]volume.Backend{.{
        .read = scriptedRead,
        .write = scriptedWrite,
        .secondary = scriptedSecondary,
    }};
    volume.setRungsForTest(&scripted);
    defer volume.restoreRungsForTest();

    try std.testing.expect(volume.sub.read());
    try std.testing.expectEqual(@as(?u8, 10), volume.sub.level.?());
    try std.testing.expect(volume.sub.writable());

    volume.sub.write(.apply, 50);
    try std.testing.expectEqual(@as(?u8, 10), volume.sub.level.?());
    try std.testing.expect(volume.sub.writable());
}

test "a failed write with no readable backend clears presence and writability" {
    scripted_read = .{ .pct = 30, .muted = false };
    scripted_write_ok = false;
    scripted_secondary_ok = true;
    const scripted = [_]volume.Backend{.{
        .read = scriptedRead,
        .write = scriptedWrite,
        .secondary = scriptedSecondary,
    }};
    volume.setRungsForTest(&scripted);
    defer volume.restoreRungsForTest();

    try std.testing.expect(volume.sub.read());
    try std.testing.expectEqual(@as(?u8, 30), volume.sub.level.?());
    scripted_read = null;

    volume.sub.write(.apply, 75);
    try std.testing.expectEqual(@as(?u8, null), volume.sub.level.?());
    try std.testing.expect(!volume.sub.writable());
}

test "a failed mute toggle re-reads the sink" {
    scripted_read = .{ .pct = 20, .muted = false };
    scripted_write_ok = true;
    scripted_secondary_ok = false;
    const scripted = [_]volume.Backend{.{
        .read = scriptedRead,
        .write = scriptedWrite,
        .secondary = scriptedSecondary,
    }};
    volume.setRungsForTest(&scripted);
    defer volume.restoreRungsForTest();

    try std.testing.expect(volume.sub.read());
    scripted_secondary_ok = false;
    volume.sub.secondary.?();
    try std.testing.expectEqual(@as(?u8, 20), volume.sub.level.?());
}

test "label honors configuration" {
    var cfg = bar_config.Config{};
    cfg.volume_format = "Level {pct}";
    cfg.volume_muted_format = "Silenced {state}";
    var buf: [128]u8 = undefined;
    volume.setDisplayForTest(42, false);
    try std.testing.expectEqualStrings("Level 42", volume.label(&cfg, &buf).text);
    try std.testing.expectEqualStrings("42", valueSpan(volume.label(&cfg, &buf)));
    volume.setDisplayForTest(42, true);
    try std.testing.expectEqualStrings("Silenced mute", volume.label(&cfg, &buf).text);
    try std.testing.expectEqual(@as(usize, 0), volume.label(&cfg, &buf).value_len);
    volume.setDisplayForTest(42, false);
}

test "label default formats" {
    var buf: [128]u8 = undefined;
    volume.setDisplayForTest(33, false);
    try std.testing.expectEqualStrings("VOL 33%", volume.label(&bar_config.Config{}, &buf).text);
    try std.testing.expectEqualStrings("33%", valueSpan(volume.label(&bar_config.Config{}, &buf)));
    volume.setDisplayForTest(33, true);
    try std.testing.expectEqualStrings("MUTE", volume.label(&bar_config.Config{}, &buf).text);
    volume.setDisplayForTest(33, false);
}

// ---------------------------------------------------------------------------
// The no-backend display contract. With every rung failed there is no sink to
// have muted anything, so the segment must not claim `VOL 0%`.

test "no backend renders MUTE rather than VOL 0%" {
    var cfg = bar_config.Config{};
    cfg.volume_format = "VOL {pct}%";
    cfg.volume_muted_format = "MUTE";
    var buf: [128]u8 = undefined;

    // A value is set and then cleared, which is the no-backend start-up
    // condition: the forced-mute path owns the display.
    volume.setDisplayForTest(0, false);
    volume.clearValueForTest();
    try std.testing.expectEqualStrings("MUTE", volume.label(&cfg, &buf).text);
}

test "a read value un-mutes the display again" {
    var cfg = bar_config.Config{};
    cfg.volume_format = "VOL {pct}%";
    cfg.volume_muted_format = "MUTE";
    var buf: [128]u8 = undefined;

    // setDisplayForTest also sets the has-value flag (a supplied pct is a
    // level some rung read), so the un-muted format returns.
    volume.setDisplayForTest(42, false);
    try std.testing.expectEqualStrings("VOL 42%", volume.label(&cfg, &buf).text);
}
