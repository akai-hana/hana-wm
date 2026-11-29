//! Registry-agnostic unit tests for the systatus per-readout segment binding.
//! The `subs` registry is build-generated from file presence (build.zig's
//! buildSubsRegistryModule), and each readout is promoted to its OWN standalone
//! bar segment (`segmentFor(i)`, indexed identically to `subs[i]`), so no
//! concrete readout name ("cpu", "batt", ...) is ever hardcoded here: pinning
//! one would make the suite fail the moment a readout file is added or removed
//! -- precisely the open-module churn this surface is designed to absorb.

// Declared here, next to the imports that make it necessary.
// build-gate: seg_systatus

const std = @import("std");
const systatus = @import("bar.systatus");

test "segmentFor promotes every readout to a distinct, non-interactive segment" {
    // One segment per readout, named after it, in the same order as `subs`
    // (build.zig emits `segmentFor(i)` for `i` == the sub's registry index,
    // so the bar's `[bar.layout.*]`.segments resolution lands on subs[i]).
    inline for (systatus.subs, 0..) |sub, i| {
        const seg = systatus.segmentFor(i);
        try std.testing.expectEqualStrings(sub.name, seg.name);
        try std.testing.expect(!seg.clickable);
    }

    // Segment names are unique across the registry (the bar resolves segments
    // by name, so a duplicate would be ambiguous).
    var seen = std.StringHashMap(void).init(std.testing.allocator);
    defer seen.deinit();
    for (systatus.subs) |sub| {
        try std.testing.expect(!seen.contains(sub.name));
        try seen.put(sub.name, {});
    }
}

test "segmentFor wires the readout lifecycle and lean draw hooks" {
    const seg = systatus.segmentFor(0);
    // Readouts self-appoint their 2 s poll cadence and flag dirty redraws...
    try std.testing.expect(seg.pollTimeoutMs != null);
    try std.testing.expect(seg.onPollWakeup != null);
    try std.testing.expect(seg.consumeRedrawRequest != null);
    try std.testing.expect(seg.naturalWidth != null);
    try std.testing.expect(seg.draw != null);
    // ...and are deliberately not interactive: no click/scroll/drag surface.
    try std.testing.expect(!seg.clickable);
}

// --- per-readout parsers -------------------------------------------------
//
// These live in the readout FILES (cpu.zig / ram.zig / batt.zig), not in the
// systatus core, and they are tested from here rather than inline because this
// build only ever runs `*_test` module roots: a `test` block inside an
// ordinary module is never compiled. Importing the concrete readouts here is
// safe against the deletion matrix because that matrix runs `zig build` (exe
// only) and never the test step; `zig build test` only runs in the full tree.
const cpu = @import("bar.cpu");
const ram = @import("bar.ram");
const batt = @import("bar.batt");

test "parseCpuLine sums the fields and pairs idle with iowait" {
    const sample = cpu.parseCpuLine("cpu  100 20 30 400 50 0 0 0 0 0\ncpu0 1 1 1\n").?;
    try std.testing.expectEqual(@as(u64, 600), sample.total);
    try std.testing.expectEqual(@as(u64, 450), sample.idle);
}

test "parseCpuLine without an iowait column still parses" {
    const sample = cpu.parseCpuLine("cpu  10 20 30 40\n").?;
    try std.testing.expectEqual(@as(u64, 100), sample.total);
    try std.testing.expectEqual(@as(u64, 40), sample.idle);
}

test "parseCpuLine rejects a per-core line and malformed fields" {
    try std.testing.expectEqual(@as(?cpu.Sample, null), cpu.parseCpuLine("cpu0 1 2 3 4\n"));
    try std.testing.expectEqual(@as(?cpu.Sample, null), cpu.parseCpuLine("cpu  1 x 3 4\n"));
    try std.testing.expectEqual(@as(?cpu.Sample, null), cpu.parseCpuLine(""));
}

test "parseCpuLine stops at the aggregate line and keeps the per-CPU tail out" {
    // A kernel reporting only 4 aggregate counters leaves the tokenizer with
    // fewer tokens than the field array; it must stop at the newline rather
    // than walk into "cpu0" and fail the whole parse on a non-numeric token --
    // a failed parse would make the readout vanish rather than report a
    // number.
    const sample = cpu.parseCpuLine("cpu  10 20 30 40\ncpu0 1 1 1 1\ncpu1 1 1 1 1\n").?;
    try std.testing.expectEqual(@as(u64, 100), sample.total);
    try std.testing.expectEqual(@as(u64, 40), sample.idle);

    // Same guard with a trailing "\r" (CRLF-ish /proc padding).
    const crlf = cpu.parseCpuLine("cpu  10 20 30 40\r\ncpu0 1 1 1 1\r\n").?;
    try std.testing.expectEqual(@as(u64, 100), crlf.total);
    try std.testing.expectEqual(@as(u64, 40), crlf.idle);
}

test "parseCpuLine sums a long field line rather than dropping the tail" {
    // 12 aggregate counters. A fixed 8-slot array would drop guest/guest_nice
    // here, under-counting `total` and skewing every derived percentage.
    const sample = cpu.parseCpuLine("cpu  100 20 30 400 50 7 8 9 10 11 12 13\n").?;
    try std.testing.expectEqual(@as(u64, 670), sample.total);
    try std.testing.expectEqual(@as(u64, 450), sample.idle);
}

test "aggregateLineComplete accepts a short read that kept the whole first line" {
    // The regression this guards: /proc/stat grows one line per logical CPU
    // (3.1 KiB on 16 cores) so the read buffer is smaller than the file on any
    // modern box. Rejecting that outright returned null every tick and the
    // segment rendered nothing but its gap.
    const head = "cpu  100 20 30 400 50 7 8 9 10 11\ncpu0 5 5 5 5";
    try std.testing.expect(cpu.aggregateLineComplete(head, true));

    // Full read: always fine, no probe needed.
    try std.testing.expect(cpu.aggregateLineComplete("cpu  1 2 3 4\n", false));

    // Truncated INSIDE the aggregate line: the total would be a lie.
    try std.testing.expect(!cpu.aggregateLineComplete("cpu  100 20 30 400 50 7 8 9 1", true));
    try std.testing.expect(!cpu.aggregateLineComplete("", true));
}

test "utilBetween reports busy percent over the interval" {
    const a: cpu.Sample = .{ .total = 100, .idle = 60 };
    const b: cpu.Sample = .{ .total = 200, .idle = 80 };
    // 100 jiffies elapsed, 20 of them idle -> 80% busy.
    try std.testing.expectEqual(@as(?u8, 80), cpu.utilBetween(a, b));
}

test "bootAverage renders the first sample so the segment is never blank" {
    // The first read has no predecessor, so without a boot average the CPU
    // segment stays collapsed for a whole tick on every boot while RAM/VOL/BRT
    // render immediately. /proc/stat's counters are cumulative from boot,
    // so the since-boot average is the real measurement available from one
    // read: 200 jiffies counted, 120 idle -> 40% busy.
    const first: cpu.Sample = .{ .total = 200, .idle = 120 };
    try std.testing.expectEqual(@as(?u8, 40), cpu.bootAverage(first));
}

test "bootAverage is null when the kernel has counted nothing" {
    const empty: cpu.Sample = .{ .total = 0, .idle = 0 };
    try std.testing.expectEqual(@as(?u8, null), cpu.bootAverage(empty));
}

test "utilBetween returns null when the counters rewind" {
    const a: cpu.Sample = .{ .total = 1000, .idle = 600 };
    const b: cpu.Sample = .{ .total = 5, .idle = 1 };
    // VM suspend: the kernel restarts its counters, so there is no interval.
    try std.testing.expectEqual(@as(?u8, null), cpu.utilBetween(a, b));
}

test "utilBetween reports 0 for a fully idle interval" {
    const a: cpu.Sample = .{ .total = 100, .idle = 100 };
    const b: cpu.Sample = .{ .total = 200, .idle = 200 };
    try std.testing.expectEqual(@as(?u8, 0), cpu.utilBetween(a, b));
}

test "utilBetween clamps an idle delta larger than the total delta" {
    // Defensive: a malformed or partially rewound sample must not underflow
    // the busy calculation into a panic.
    const a: cpu.Sample = .{ .total = 100, .idle = 10 };
    const b: cpu.Sample = .{ .total = 110, .idle = 200 };
    try std.testing.expectEqual(@as(?u8, 0), cpu.utilBetween(a, b));
}

test "parseRamField extracts the value" {
    const s = "MemTotal:       16299896 kB\nMemAvailable:    12345678 kB\nMemFree:          111 kB\n";
    try std.testing.expectEqual(@as(?u64, 16299896), ram.parseRamField(s, "MemTotal:"));
    try std.testing.expectEqual(@as(?u64, 12345678), ram.parseRamField(s, "MemAvailable:"));
    try std.testing.expectEqual(@as(?u64, null), ram.parseRamField(s, "SwapTotal:"));
}

test "usedPct computes the used fraction" {
    try std.testing.expectEqual(@as(?u8, 24), ram.usedPct(16299896, 12345678));
    try std.testing.expectEqual(@as(?u8, 100), ram.usedPct(100, 0));
    try std.testing.expectEqual(@as(?u8, 0), ram.usedPct(100, 100));
}

test "usedPct clamps when available exceeds total" {
    // The kernel can report more available than total on a busy machine; the
    // saturating subtract and the clamp keep that off the bar as 101%.
    try std.testing.expectEqual(@as(?u8, 0), ram.usedPct(100, 150));
}

test "usedPct refuses a zero total" {
    try std.testing.expectEqual(@as(?u8, null), ram.usedPct(0, 0));
}

test "parseCapacity trims, parses and range-checks" {
    try std.testing.expectEqual(@as(?u8, 87), batt.parseCapacity("87\n"));
    try std.testing.expectEqual(@as(?u8, 0), batt.parseCapacity(" 0 \n"));
    try std.testing.expectEqual(@as(?u8, 100), batt.parseCapacity("100\n"));
    // Out of range is rejected rather than painted as a level.
    try std.testing.expectEqual(@as(?u8, null), batt.parseCapacity("101\n"));
    try std.testing.expectEqual(@as(?u8, null), batt.parseCapacity("255\n"));
    try std.testing.expectEqual(@as(?u8, null), batt.parseCapacity(""));
    try std.testing.expectEqual(@as(?u8, null), batt.parseCapacity("abc\n"));
}

test "the bar's painted-width report drives the reservation" {
    // The reservation depends on the bar-owned painted-width handoff; without
    // it a segment locks onto its startup width, clipped by its right
    // neighbours. Exercise the handoff end to end: report a width, read the
    // reservation back, and check the row reserves what actually painted.
    inline for (systatus.subs, 0..) |_, i| {
        const seg = systatus.segmentFor(i);
        const report = seg.onPainted orelse return error.TestUnexpectedResult;

        // Nothing painted yet -> the fresh-bar reservation (0).
        try std.testing.expectEqual(@as(u16, 0), seg.naturalWidth.?(undefined, 999));

        report(57);
        try std.testing.expectEqual(@as(u16, 57), seg.naturalWidth.?(undefined, 999));

        // An absent readout reports 0, and the reservation collapses with it
        // rather than staying pinned at the last painted width.
        report(0);
        try std.testing.expectEqual(@as(u16, 0), seg.naturalWidth.?(undefined, 999));

        // Leaving the singleton dirty between readouts would leak one
        // readout's width into the next one's reservation, so reset it.
        report(0);
    }
}

// The pure half of a systatus segment: `render` is the formatting half --
// layout and the value-span bookkeeping -- over explicit arguments rather
// than module globals, so it is testable headlessly.

test "render lays out label, space and value, and reports the value span" {
    var buf: [64]u8 = undefined;
    const r = systatus.render("RAM", .{ .text = "42%" }, &buf);
    try std.testing.expectEqualStrings("RAM 42%", r.text);
    try std.testing.expectEqualStrings("42%", r.text[r.value_start..][0..r.value_len]);
    // The span must start right after "RAM ".
    try std.testing.expectEqual(@as(usize, 4), r.value_start);
}

test "render does not assume the value is a percentage" {
    // The Sample exists so the core does not hardcode "{d}%" and a readout
    // can be any text, not only a percentage.
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "2.4G", "up", "3 of 7", "", "\xc2\xb5F" }) |value| {
        const r = systatus.render("DISK", .{ .text = value }, &buf);
        var want: [64]u8 = undefined;
        @memcpy(want[0.."DISK ".len], "DISK ");
        @memcpy(want["DISK ".len..][0..value.len], value);
        try std.testing.expectEqualStrings(want[0 .. "DISK ".len + value.len], r.text);
        try std.testing.expectEqualStrings(value, r.text[r.value_start..][0..r.value_len]);
    }
}

test "render never reports a span reaching past the text it returns" {
    // Truncation must shorten the span. If it did not, the painter would
    // colour bytes that are not in the buffer at all.
    var buf: [10]u8 = undefined;
    const r = systatus.render("LONG", .{ .text = "12345678" }, &buf);
    try std.testing.expect(r.text.len <= buf.len);
    try std.testing.expect(r.value_start + r.value_len <= r.text.len);
}

test "render handles an empty value as a zero-length span" {
    // A readout that reports presence with no number still gets its label, and
    // the span collapses so nothing is tinted.
    var buf: [64]u8 = undefined;
    const r = systatus.render("BAT", .{ .text = "" }, &buf);
    try std.testing.expectEqualStrings("BAT ", r.text);
    try std.testing.expectEqual(@as(usize, 0), r.value_len);
}

test "percentSample formats the percentage readout the existing modules use" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("42%", systatus.percentSample(&buf, 42).text);
    try std.testing.expectEqualStrings("0%", systatus.percentSample(&buf, 0).text);
    try std.testing.expectEqualStrings("100%", systatus.percentSample(&buf, 100).text);
}
