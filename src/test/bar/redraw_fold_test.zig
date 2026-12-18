//! The consume-all redraw drain (`segmod.foldProbes`) used by production
//! `render.foldModuleRedraw`.
//!
//! One fold pass must consume EVERY pending module request, not just the first:
//! the batched redraw loop iterates per settle ROUND, so a short-circuiting
//! drain would strand each later pending request behind its own round -- five
//! boot segments against a four-round cap is the stall these tests exist to
//! prevent. `foldProbes` reports each consumed probe's index so the production
//! caller classifies width-stable vs width-changing requests in the same pass.

// Declared here, next to the import that makes it necessary, rather than in
// a build.zig table that had to be kept in agreement with them by hand.
// build-gate: bar

const std = @import("std");
const segmod = @import("segment");

/// Mutable cells standing in for module-level `consumeRedrawRequest` state
/// (Zig has no closures over locals, so probes read test-owned globals).
var pending0 = true;
var pending2 = true;

fn probe0() bool {
    const v = pending0;
    pending0 = false;
    return v;
}
fn probe2() bool {
    const v = pending2;
    pending2 = false;
    return v;
}
fn probeAlwaysPending() bool {
    return true;
}

const three = [_]?*const fn () bool{ probe0, null, probe2 };

const Hits = struct {
    seen: [three.len]bool = @splat(false),

    fn onPending(self: *Hits, i: usize) void {
        self.seen[i] = true;
    }
};

test "one fold pass consumes every pending request, not just the first" {
    // A null in the middle and a LATER probe pending: the walk must not
    // stop before reaching the end of the list.
    pending0 = true;
    pending2 = true;
    var hits: Hits = .{};
    try std.testing.expect(segmod.foldProbes(&hits, three[0..], Hits.onPending));
    try std.testing.expect(hits.seen[0]);
    try std.testing.expect(!hits.seen[1]);
    try std.testing.expect(hits.seen[2]);

    // Every pending probe was consumed by its own call in that single pass.
    // A second fold with nothing re-pended must be a no-op -- this is the
    // consume-once half, and it is what keeps a settled bar from folding
    // forever.
    var second: Hits = .{};
    try std.testing.expect(!segmod.foldProbes(&second, three[0..], Hits.onPending));
    try std.testing.expect(!second.seen[0] and !second.seen[2]);
    try std.testing.expect(!pending0);
    try std.testing.expect(!pending2);
}

test "a fold with nothing pending reports false" {
    pending0 = false;
    pending2 = false;
    var hits: Hits = .{};
    try std.testing.expect(!segmod.foldProbes(&hits, three[0..], Hits.onPending));
    try std.testing.expect(!hits.seen[0] and !hits.seen[2]);
}

test "a null entry is skipped, and later probes still fold" {
    // Every segment may omit the hook; the walk must step over the nulls
    // without losing a request queued behind one.
    pending0 = false;
    pending2 = true;
    var hits: Hits = .{};
    try std.testing.expect(segmod.foldProbes(&hits, three[0..], Hits.onPending));
    try std.testing.expect(!hits.seen[0] and !hits.seen[1] and hits.seen[2]);
    try std.testing.expect(!pending2);
}

test "a permanently re-requesting probe cannot silence later pending work" {
    // The runaway-module shape: probe0 answers true forever (never actually
    // consumes). A short-circuit fold would answer true and strand probe2;
    // the consume-all fold still runs probe2 and consumes it.
    pending2 = true;
    const RunawayHits = struct {
        seen: [3]bool = @splat(false),

        fn onPending(self: *@This(), i: usize) void {
            self.seen[i] = true;
        }
    };
    const runaway = [_]?*const fn () bool{ probeAlwaysPending, null, probe2 };
    var hits: RunawayHits = .{};
    try std.testing.expect(segmod.foldProbes(&hits, runaway[0..], RunawayHits.onPending));
    try std.testing.expect(hits.seen[0] and !hits.seen[1] and hits.seen[2]);
    try std.testing.expect(!pending2);
    // The runaway itself stays pending -- the fold reports work existed; the
    // iteration cap in updateIfDirty (not silence) is what bounds it.
    var second: RunawayHits = .{};
    try std.testing.expect(segmod.foldProbes(&second, runaway[0..], RunawayHits.onPending));
    try std.testing.expect(second.seen[0]);
}
