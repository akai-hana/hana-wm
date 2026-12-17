//! Golden-sequence tests for the sync layer: a recording sink captures every
//! queued request; each scenario asserts the exact op sequence.

// Declared here, next to the imports that make it necessary, rather than in a
// build.zig table that had to be kept in agreement with them by hand.
// build-gate: tiling, minimize, fullscreen

const std = @import("std");
const testing = std.testing;

const model = @import("model");
const sink = @import("sink");

const helpers = @import("helpers");
const test_sink = @import("test_sink");
const build_options = @import("build_options");
const focus = @import("focus");
const window_state_ops = @import("window_state_ops");
const minimize = if (build_options.has_minimize) @import("window.minimize") else struct {};
const fullscreen = if (build_options.has_fullscreen) @import("window.fullscreen") else struct {};
const recon = @import("reconcile");

const cfg_bw = helpers.cfg_bw;
const focused_pixel = helpers.focused_pixel;
const unfocused_pixel = helpers.unfocused_pixel;
const testColor = helpers.testColor;

/// Golden master-layout rects on the standard 800x600 fixture (gap 8 /
/// border 2, default 50/50 split), derived from the shared constants instead
/// of magic literals: any resize of std_wa/std_env propagates to every golden
/// assertion. Formulas mirror tiling/modules/master.zig (totalInset,
/// stackSeamMargin); these are the rects the recorded ops assert against.
const golden = struct {
    const gap: u16 = helpers.std_env.margins.gap; // 8
    const border: u16 = helpers.std_env.margins.border; // 2
    /// Outer gap both sides + both borders (master.zig totalInset).
    const total_inset: u16 = gap *| 2 +| border *| 2; // 20
    /// Half-gap toward the stack + row pitch (master.zig stackSeamMargin).
    const seam: u16 = gap / 2 +| (gap +| border *| 2); // 16
    const inner_h: u16 = helpers.std_wa.height -| total_inset; // 580
    const split_w: u16 = helpers.std_wa.width / 2; // round(800 * 0.5) = 400

    /// Single window filling the master pane.
    const single = model.Rect{
        .x = @intCast(gap),
        .y = @intCast(gap),
        .width = helpers.std_wa.width -| total_inset,
        .height = inner_h,
    };
    /// Master pane of a two-window 50/50 split.
    const master = model.Rect{
        .x = @intCast(gap),
        .y = @intCast(gap),
        .width = split_w -| seam,
        .height = inner_h,
    };
    /// Stack pane of a two-window 50/50 split: origin = master_w, then a
    /// half-gap step; the stack column shrinks by the same seam.
    const stack = model.Rect{
        .x = @intCast(split_w +| gap / 2),
        .y = @intCast(gap),
        .width = split_w -| seam,
        .height = inner_h,
    };
    /// Fullscreen rect: the entire work area.
    const fullscreen = helpers.std_wa;
};

const Recorder = test_sink.TestSink(.record);

const Fixture = struct {
    m: model.Model,
    rec: Recorder,
    ctx: recon.Ctx,

    fn init(self: *Fixture) void {
        // makeModel resets the minimize/fullscreen/floating module stores, so
        // capacity/seq bookkeeping never leaks across scenarios and the
        // tests pass in any order.
        self.* = .{
            .m = helpers.makeModel(),
            .rec = .{},
            .ctx = undefined,
        };
        recon.init();
        self.ctx = helpers.makeCtx(self.rec.sink(), testColor, helpers.std_wa);
    }

    fn deinit(self: *Fixture) void {
        self.rec.deinit();
        minimize.deinit();
        recon.init();
    }

    fn reconcile(self: *Fixture, opts: recon.Opts) void {
        recon.run(&self.m, &self.ctx, opts);
    }
};

// Spawn

test "spawn: first show replays map/pixel/bw/geom ABOVE; steady state delta-sends nothing" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    helpers.regCur(&fx.m, 101);
    focus.setFocus(&fx.m, 101);

    fx.reconcile(.{});

    // First send on 800x600 (gap 8 / border 2): ledger empty => "moved" =>
    // winner rides ABOVE; map precedes geometry; border width folds into the
    // geometry request.
    try fx.rec.expectLen(3);
    try fx.rec.expectMap(0, 101);
    try fx.rec.expectPixel(1, 101, focused_pixel);
    try fx.rec.expectGeomBw(2, 101, golden.single, cfg_bw, .above);

    // Steady state: delta-send elides unchanged map/pixel/bw/geom; the server
    // already holds this exact desired state (still re-computed each reconcile).
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(0);

    // force_restack: only the winner's raise changed, so just the geometry
    // request carrying the merged ABOVE is sent.
    fx.rec.clear();
    fx.reconcile(.{ .force_restack = true });
    try fx.rec.expectLen(1);
    try fx.rec.expectGeomRect(0, 101, golden.single, .above);
}

// Focus color flip

test "focus change: delta-sends ONLY the two border pixels, no raise" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    helpers.regCur(&fx.m, 201);
    helpers.regCur(&fx.m, 202);
    focus.setFocus(&fx.m, 201);
    fx.reconcile(.{}); // baseline: 201 master (winner ABOVE), 202 stack

    focus.setFocus(&fx.m, 202);
    fx.rec.clear();
    fx.reconcile(.{});

    // Delta-apply: the focus flip only changes the two border PIXELs; rect,
    // border width, and map are unchanged (elided). No raise: no motion.
    try fx.rec.expectLen(2);
    try fx.rec.expectPixel(0, 201, unfocused_pixel);
    try fx.rec.expectPixel(1, 202, focused_pixel);
}

// Fullscreen enter/exit

test "fullscreen enter: winner fullscreened (rect=screen, bw=0), others parked; exit restores" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    helpers.regCur(&fx.m, 301);
    helpers.regCur(&fx.m, 302);
    focus.setFocus(&fx.m, 301);
    fx.reconcile(.{}); // baseline tiled

    _ = fullscreen.toggleFullscreen(&fx.m, 301);
    fx.rec.clear();
    fx.reconcile(.{ .force_restack = true });

    // 301: full-screen rect, bw=0, pixel=0, ABOVE (visible, not parked, so
    // only pixel/geom+bw sent). 302: ONE merged park request.
    try fx.rec.expectLen(3);
    try fx.rec.expectPixel(0, 301, 0);
    try fx.rec.expectGeomBw(1, 301, golden.fullscreen, 0, .above);
    try fx.rec.expectPark(2, 302);

    _ = fullscreen.toggleFullscreen(&fx.m, 301);
    fx.rec.clear();
    fx.reconcile(.{});

    // Exit restores width AND pixel: 301 moved off the full-screen slot =>
    // pixel+geom+bw (no map: never parked); 302 unparkers => map+geom.
    try fx.rec.expectLen(4);
    try fx.rec.expectPixel(0, 301, focused_pixel);
    try fx.rec.expectGeomBw(1, 301, golden.master, cfg_bw, .above);
    try fx.rec.expectMap(2, 302);
    try fx.rec.expectGeomRect(3, 302, golden.stack, null);
}

test "pinned tiled window adopts a foreign workspace's layout instead of keeping its home geometry" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    // A two-window workspace gives the future pinned window a master half-split
    // as its home geometry.
    const ws2 = model.WSId.fromIndex(2);
    try window_state_ops.register(&fx.m, 801, ws2);
    try window_state_ops.register(&fx.m, 802, ws2);
    fx.m.current = ws2;
    focus.setFocus(&fx.m, 801);
    fx.reconcile(.{}); // baseline: 801 master, 802 stack

    // Mod+Shift+5 on the tiled window: pin it to every workspace.
    fx.m.store.getPtr(801).?.mask = model.ALL_MASK;

    // Switch to an EMPTY workspace. The pinned window is now the only tiled
    // window here, so it must fill the single slot -- not stay at the master
    // half-width it held on its home workspace.
    fx.m.current = model.WSId.fromIndex(1);
    fx.rec.clear();
    fx.reconcile(.{});

    var pinned_rect: ?model.Rect = null;
    for (fx.rec.ops.items) |op| {
        if (op != .configure) continue;
        if (op.configure.win != 801) continue;
        pinned_rect = op.configure.rect;
    }
    try testing.expect(pinned_rect != null);
    try testing.expectEqual(golden.single, pinned_rect.?);
}

test "all-view tiles foreign workspaces' tiled windows into the current layout" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    // Current workspace 0: one tiled window filling the screen.
    helpers.regCur(&fx.m, 101);
    focus.setFocus(&fx.m, 101);
    fx.reconcile(.{}); // baseline: 101 single

    // Workspace 1: two tiled windows, reconciled there so they have real
    // sent geometry to keep if the all-view pass treats them as orphans.
    const ws1 = model.WSId.fromIndex(1);
    try window_state_ops.register(&fx.m, 201, ws1);
    try window_state_ops.register(&fx.m, 202, ws1);
    fx.m.current = ws1;
    focus.setFocus(&fx.m, 201);
    fx.reconcile(.{}); // 201 master, 202 stack

    // Back on workspace 0, enter all-view (Mod+5): every workspace's windows
    // are visible here, so all three must tile together in THIS workspace's
    // layout instead of two sitting at their home two-window geometry.
    fx.m.current = model.WSId.fromIndex(0);
    fx.m.all_view_active = true;
    fx.rec.clear();
    fx.reconcile(.{});

    var r201: ?model.Rect = null;
    var r202: ?model.Rect = null;
    for (fx.rec.ops.items) |op| {
        if (op != .configure) continue;
        const r = op.configure.rect orelse continue;
        if (op.configure.win == 201) r201 = r;
        if (op.configure.win == 202) r202 = r;
    }
    // Both foreign windows were re-placed by the three-window layout: they now
    // share the stack column, split into two rows, instead of keeping the
    // master/stack halves they held on their home workspace.
    try testing.expect(r201 != null);
    try testing.expect(r202 != null);
    try testing.expectEqual(golden.stack.x, r201.?.x);
    try testing.expectEqual(golden.stack.width, r201.?.width);
    try testing.expectEqual(golden.stack.x, r202.?.x);
    try testing.expectEqual(golden.stack.width, r202.?.width);
    try testing.expect(r201.?.y != r202.?.y);
    try testing.expect(!std.meta.eql(r201.?, golden.master));
    try testing.expect(!std.meta.eql(r202.?, golden.stack));
}

test "fullscreen enter keeps sibling geometry, only repositions it off-screen" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    helpers.regCur(&fx.m, 501);
    helpers.regCur(&fx.m, 502);
    focus.setFocus(&fx.m, 501);
    fx.reconcile(.{}); // baseline tiled

    // Baseline geometry (master 501 / stack 502) that the sibling must
    // preserve unchanged across the fullscreen session.
    try fx.rec.expectGeomBw(2, 501, golden.master, cfg_bw, .above);
    try fx.rec.expectGeomBw(5, 502, golden.stack, cfg_bw, null);

    _ = fullscreen.toggleFullscreen(&fx.m, 501);
    fx.rec.clear();
    fx.reconcile(.{ .force_restack = true });

    // 501 owns the screen. 502 gets ONLY the merged park: its size+Y are
    // preserved (X pushed off-screen); 501 sends only its three changed attrs.
    try fx.rec.expectLen(3);
    try fx.rec.expectPixel(0, 501, 0);
    try fx.rec.expectGeomBw(1, 501, golden.fullscreen, 0, .above);
    try fx.rec.expectPark(2, 502);

    // Exiting fullscreen replays 502 at its ORIGINAL geometry — identical
    // size and position, so the sibling never visibly resizes.
    _ = fullscreen.toggleFullscreen(&fx.m, 501);
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(4);
    try fx.rec.expectPixel(0, 501, focused_pixel);
    try fx.rec.expectGeomBw(1, 501, golden.master, cfg_bw, .above);
    try fx.rec.expectMap(2, 502);
    try fx.rec.expectGeomRect(3, 502, golden.stack, null);
}

test "fullscreen enter: pinned float stays visible above the cover; unpinned floats park" {
    if (!build_options.has_fullscreen) return error.SkipZigTest;
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    helpers.regCur(&fx.m, 701);
    const pinned_rect: model.Rect = .{ .x = 40, .y = 30, .width = 320, .height = 240 };
    try helpers.addFloating(&fx.m, 702, pinned_rect);
    // Mod+Shift+5 (pin_window) marks the float for every workspace.
    fx.m.store.getPtr(702).?.mask = model.ALL_MASK;
    try helpers.addFloating(&fx.m, 703, .{ .x = 100, .y = 120, .width = 260, .height = 180 });
    focus.setFocus(&fx.m, 701);
    fx.reconcile(.{}); // baseline: 701 tiled, both floats visible

    _ = fullscreen.toggleFullscreen(&fx.m, 701);
    fx.rec.clear();
    fx.reconcile(.{ .force_restack = true });

    // 701 takes the screen. 703 is an ordinary float on this workspace, so it
    // parks. 702 is pinned: it keeps its rect and the re-assert replays it
    // above the covering winner, so "all workspaces" really means on screen.
    try fx.rec.expectLen(4);
    try fx.rec.expectPixel(0, 701, 0);
    try fx.rec.expectGeomBw(1, 701, golden.fullscreen, 0, .above);
    try fx.rec.expectPark(2, 703);
    try fx.rec.expectStackOnly(3, 702, .above);
}

test "fullscreen enter: a floating cover is re-raised under the pinned float, not over it" {
    if (!build_options.has_fullscreen) return error.SkipZigTest;
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    const cover_rect: model.Rect = .{ .x = 60, .y = 50, .width = 400, .height = 300 };
    try helpers.addFloating(&fx.m, 711, cover_rect);
    try helpers.addFloating(&fx.m, 712, .{ .x = 240, .y = 200, .width = 260, .height = 180 });
    fx.m.store.getPtr(712).?.mask = model.ALL_MASK;
    focus.setFocus(&fx.m, 712);
    fx.reconcile(.{}); // baseline: both floats visible

    // A FLOATING cover takes the screen: its raise arms the float re-assert
    // just like a tiled one, so the pinned float still ends up on top.
    _ = fullscreen.toggleFullscreen(&fx.m, 711);
    fx.rec.clear();
    fx.reconcile(.{ .force_restack = true });

    try fx.rec.expectLen(3);
    try fx.rec.expectPixel(0, 711, 0);
    try fx.rec.expectGeomBw(1, 711, golden.fullscreen, 0, .above);
    try fx.rec.expectStackOnly(2, 712, .above);
}

// Park / unpark

test "minimize parks every pass; restore replays original slot geometry" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    helpers.regCur(&fx.m, 401);
    helpers.regCur(&fx.m, 402);
    focus.setFocus(&fx.m, 401);
    fx.reconcile(.{}); // baseline

    try minimize.minimize(&fx.m, 402);
    // Minimizing the stack window grows 401 to full master width (moved =>
    // winner ABOVE); 402 emits ONE merged park request.
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(2);
    try fx.rec.expectGeomRect(0, 401, golden.single, .above);
    try fx.rec.expectPark(1, 402);

    // Idempotent reconcile while minimized: delta-sends nothing (401 unchanged,
    // 402 already parked), though every desire is still re-computed.
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(0);

    // Restore: 401 shrinks back (moved => winner ABOVE); 402 unparks with
    // map + geometry (pixel/bw preserved across the park).
    minimize.restore(&fx.m, 402);
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(3);
    try fx.rec.expectGeomRect(0, 401, golden.master, .above);
    try fx.rec.expectMap(1, 402);
    try fx.rec.expectGeomRect(2, 402, golden.stack, null);
}

// Fullscreen -> minimize -> restore -> un-fullscreen
// The fullscreen-prev window's saved slot must survive restore, ending fully tiled.
test "fs->min->restore->unfs retiles instead of stranding an orphan" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    helpers.regCur(&fx.m, 601);
    helpers.regCur(&fx.m, 602);
    focus.setFocus(&fx.m, 601);
    fx.reconcile(.{}); // baseline tiled: both placed

    // Enter fullscreen: 601 takes the screen (bw=0, pixel=0, ABOVE), 602
    // parks; 601 (visible, not parked) sends only pixel/geom+bw.
    _ = fullscreen.toggleFullscreen(&fx.m, 601);
    fx.rec.clear();
    fx.reconcile(.{ .force_restack = true });
    try fx.rec.expectLen(3);
    try fx.rec.expectPixel(0, 601, 0);
    try fx.rec.expectGeomBw(1, 601, golden.fullscreen, 0, .above);
    try fx.rec.expectPark(2, 602);

    // Minimize FROM fullscreen: 601 parks (its fullscreen record is stored
    // inside prev) - the park transition emits ONE merged park request.
    // 602 - parked by the fullscreen enter - UNPARKS into the full master
    // slot as the fallback winner (m.focused is still 601, but its desire is
    // parked): unpark transition => map + geometry (raise merged: the rect
    // moved too); its pixel/bw were preserved across the park.
    try minimize.minimize(&fx.m, 601);
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(3);
    try fx.rec.expectPark(0, 601);
    try fx.rec.expectMap(1, 602);
    try fx.rec.expectGeomRect(2, 602, golden.single, .above);

    // Restore: straight back into fullscreen. 601 replays the
    // fullscreen branch riding its unpark transition (map + geom with .above
    // merged; bw/pixel were already 0 from before). 602 - unparked by the
    // minimize step - parks AGAIN behind the returning fullscreen occupant.
    minimize.restore(&fx.m, 601);
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(3);
    try fx.rec.expectMap(0, 601);
    try fx.rec.expectGeomRect(1, 601, golden.fullscreen, .above);
    try fx.rec.expectPark(2, 602);

    // THE REGRESSION GATE - leave fullscreen: 601 returns TILED at its master
    // slot, 602 unparks into its surviving stack slot.
    _ = fullscreen.toggleFullscreen(&fx.m, 601);
    fx.rec.clear();
    fx.reconcile(.{});
    try testing.expectEqual(model.WSId.fromIndex(0), model.findHome(&fx.m, 601).?);
    try fx.rec.expectLen(4);
    try fx.rec.expectPixel(0, 601, focused_pixel);
    try fx.rec.expectGeomBw(1, 601, golden.master, cfg_bw, .above);
    try fx.rec.expectMap(2, 602);
    try fx.rec.expectGeomRect(3, 602, golden.stack, null);
}

// Workspace switch (wire shape)

test "workspace switch: leavers park, arrivers map + place ABOVE; return unpark raises" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    try window_state_ops.register(&fx.m, 501, model.WSId.fromIndex(0)); // stays here
    try window_state_ops.register(&fx.m, 502, model.WSId.fromIndex(1)); // arrives with the switch
    focus.setFocus(&fx.m, 501);
    fx.reconcile(.{}); // baseline: 501 placed, 502 parked

    fx.m.current = model.WSId.fromIndex(1);
    fx.rec.clear();
    fx.reconcile(.{ .force_restack = true });

    // 501 leaves: ONE merged park request. 502 arrives first-sight:
    // map -> pixel(color_of focused=501 => unfocused) -> geom+bw(ABOVE,
    // first sight counts as moved; also force_restack).
    try fx.rec.expectLen(4);
    try fx.rec.expectPark(0, 501);
    try fx.rec.expectMap(1, 502);
    try fx.rec.expectPixel(2, 502, unfocused_pixel);
    try fx.rec.expectGeomBw(3, 502, golden.single, cfg_bw, .above);

    // Switch back: 501's ledger kept its rect across the park; returning
    // winner counts as UNPARKED => ABOVE merged into the replay even though
    // the rect itself did not move. 502 parks again.
    // Delta-send elides pixel/bw: 501's focused color equals the value last
    // sent on the baseline reconcile, and nothing since changed it.
    fx.m.current = model.WSId.fromIndex(0);
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(3);
    try fx.rec.expectMap(0, 501);
    try fx.rec.expectGeomRect(1, 501, golden.single, .above);
    try fx.rec.expectPark(2, 502);
}

// Multi-tag orphan resurface (ledger read #1)

test "all-view orphan resurfaces at last real rect; history-less orphan parks" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    helpers.regCur(&fx.m, 701); // home workspace 0
    focus.setFocus(&fx.m, 701);
    // multi-tag onto workspace 1
    fx.m.store.getPtr(701).?.mask |= model.bit(model.WSId.fromIndex(1));
    fx.reconcile(.{}); // baseline: placed at master slot on workspace 0

    // The live rect IS what we last sent (ledger read #3 feeds assertions).
    const real_rect = recon.lastRectFor(701).?;
    try testing.expectEqual(@as(i32, golden.single.x), @as(i32, real_rect.x));
    try testing.expectEqual(@as(u16, golden.single.width), real_rect.width);

    fx.m.current = model.WSId.fromIndex(1);
    fx.rec.clear();
    fx.reconcile(.{});

    // Orphan reconcile: workspace 1's home list is empty so no placement owns 701, but
    // the mask shows it here - kept at its previous REAL geometry
    // (never parks a window with sent history). Even though it is the
    // fallback winner, the raise stays suppressed: same rect, no transition,
    // no restack (winner-raise only-on-change, ledger read #2). Delta-send:
    // the window is already mapped at that rect with that color, so there is
    // nothing to emit.
    try fx.rec.expectLen(0);
    try testing.expectEqual(real_rect, recon.lastRectFor(701).?);

    // History-less variant: registered here with mask bit for workspace 1 but NEVER
    // reconciled on its home workspace (nothing ever sent): first sighting as an
    // orphan must PARK, not materialize a bogus geometry. A window that was
    // never mapped still has to reach the server viewable, so the first park
    // is preceded by a single map (the WM maps on behalf of a redirecting
    // substructure client); the parked configure stays ONE merged request.
    fx.m.current = model.WSId.fromIndex(0);
    helpers.regCur(&fx.m, 702); // home workspace 0
    fx.m.store.getPtr(702).?.mask |= model.bit(model.WSId.fromIndex(1));
    // deliberately no reconcile on workspace 0 => 702 has no sent history
    fx.m.current = model.WSId.fromIndex(1);
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(2);
    try fx.rec.expectMap(0, 702);
    try fx.rec.expectPark(1, 702);
    try testing.expectEqual(@as(?model.Rect, null), recon.lastRectFor(702));
}

// forget() / ledger lifecycle (X ids recycle)

test "forget clears the sent ledger; next pass treats the window as first sight" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    helpers.regCur(&fx.m, 801);
    focus.setFocus(&fx.m, 801);
    fx.reconcile(.{});
    try testing.expect(recon.lastRectFor(801) != null);

    // truthRect prefers the floating anchor once the model says floating
    // (ledger read #3 contract: actions' detach base).
    const float_rect: model.Rect = .{ .x = 42, .y = 43, .width = 300, .height = 200 };
    fx.m.store.getPtr(801).?.anchor = .{ .floating = float_rect };
    try testing.expectEqual(@as(?model.Rect, float_rect), recon.truthRect(&fx.m, 801));
    fx.m.store.getPtr(801).?.anchor = .tiled;

    recon.forget(801);
    try testing.expectEqual(@as(?model.Rect, null), recon.lastRectFor(801));

    // Ledger gone => first_send => moved => winner raise replays exactly
    // like first sight. This is why stale records MUST die with unmanage:
    // a recycled X id would otherwise inherit the previous incarnation's
    // geometry through the orphan keep-last branch.
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(3);
    try fx.rec.expectMap(0, 801);
    try fx.rec.expectPixel(1, 801, focused_pixel);
    try fx.rec.expectGeomBw(2, 801, golden.single, cfg_bw, .above);
}

// Park wire shape

test "park: offscreen-X constant, ONE merged request per parked window per pass" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    // Production Sink.park folds X-offscreen + BELOW into ONE configure:
    // the X value is this constant, the stack half is BELOW (requests.zig).
    try testing.expectEqual(@as(i32, -30000), sink.offscreen_x_position);

    try window_state_ops.register(&fx.m, 901, model.WSId.fromIndex(0));
    try window_state_ops.register(&fx.m, 902, model.WSId.fromIndex(1));
    focus.setFocus(&fx.m, 901);
    fx.reconcile(.{});

    // Baseline: 902 lives on another workspace with NO sent history - first sight is
    // parked, but substructure-redirect means IT is only viewable once the WM
    // maps it, so the first park carries a single preceding map. The parked
    // configure itself is exactly ONE merged request (never a separate
    // offscreen configure plus a stack configure).
    try fx.rec.expectLen(5);
    try fx.rec.expectMap(0, 901);
    try fx.rec.expectPixel(1, 901, focused_pixel);
    try fx.rec.expectGeomBw(2, 901, golden.single, cfg_bw, .above);
    try fx.rec.expectMap(3, 902);
    try fx.rec.expectPark(4, 902);

    // Steady state: nothing changed since the baseline reconcile, so delta-send
    // elides every op (901's map/pixel/geom+bw and 902's map+park were all sent).
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(0);

    // Minimized windows ride the same single-op park shape. Only 901's park
    // is new: 902's map+park were already sent on the baseline reconcile.
    try minimize.minimize(&fx.m, 901);
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(1);
    try fx.rec.expectPark(0, 901);
}

// Per-concern send sequences (P2-47): the fused loop's helpers each own one
// wire concern — visibility (park), borders (pixel / width), geometry — and
// these tests pin the sequence each concern emits in isolation.

test "concern/visibility: parked-drift repair re-parks with ONE park, no map" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    helpers.regCur(&fx.m, 911);
    helpers.regCur(&fx.m, 912);
    focus.setFocus(&fx.m, 911);
    fx.reconcile(.{}); // baseline: both shown, both have has_rect

    // 912 minimizes: 911 grows to the full master cell (moved => winner
    // ABOVE) and 912 emits ONE park (has_rect survives the park —
    // SentEntry doc).
    try minimize.minimize(&fx.m, 912);
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(2);
    try fx.rec.expectGeomRect(0, 911, golden.single, .above);
    try fx.rec.expectPark(1, 912);

    // Steady state: parked and clean, so the off-workspace fast path elides.
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(0);

    // The client moved its parked window behind our back: markParkedDirty
    // arms the repair. Next reconcile must re-send the park — ONE op, no
    // map (has_rect survived, so the window is already viewable) and no
    // pixel/bw (they survived too).
    recon.markParkedDirty(912);
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(1);
    try fx.rec.expectPark(0, 912);

    // The repair cleared dirty: the fast path elides again.
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(0);
}

test "concern/visibility: parked-drift repair of a never-shown window does not re-map" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    // A window on an inactive workspace starts parked with no visible history:
    // the first park maps it so it can receive focus/configure.
    try window_state_ops.register(&fx.m, 951, model.WSId.fromIndex(1));
    fx.reconcile(.{});
    try fx.rec.expectLen(2);
    try fx.rec.expectMap(0, 951);
    try fx.rec.expectPark(1, 951);

    // The client moved itself while parked; the repair re-parks it. It was
    // already mapped by the first park, so only the park request is sent.
    recon.markParkedDirty(951);
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(1);
    try fx.rec.expectPark(0, 951);

    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(0);
}

test "concern/borders: a border-width-only change sends one bw configure, no raise" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    // FLOATING window: its anchor rect is layout-independent, so widening
    // the border changes bw WITHOUT moving the window (a tiled window would
    // also re-inset its cell — the merged geom+bw shape, already pinned by
    // the spawn test).
    helpers.regCur(&fx.m, 921);
    focus.setFocus(&fx.m, 921);
    model.detachTiledToFloating(&fx.m, fx.m.store.getPtr(921).?, 921, golden.single);
    fx.reconcile(.{});
    // map, pixel, geom+bw — plus the float re-assert's stack replay (a
    // floating window's first send arms it: it must come back above the
    // tiled layer, and the replay re-raises even the winner it just sent).
    try fx.rec.expectLen(4);
    try fx.rec.expectMap(0, 921);
    try fx.rec.expectPixel(1, 921, focused_pixel);
    try fx.rec.expectGeomBw(2, 921, golden.single, cfg_bw, .above);
    try testing.expect(fx.rec.ops.items[3] == .stack);
    try testing.expectEqual(@as(model.WindowId, 921), fx.rec.ops.items[3].stack.win);
    try testing.expectEqual(sink.Stack.above, fx.rec.ops.items[3].stack.s);

    // Config reload widens the border: geometry is unchanged, so the merged
    // configure carries ONLY the new bw (need_geom false, no stack: a
    // border-only change is not motion and must not raise).
    fx.ctx.env.margins.border = 5;
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(1);
    try fx.rec.expectBwOnly(0, 921, 5);

    // Steady state at the new width: elided.
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(0);
}

// The resize-parked phase (Opts.resize_parked), the bar-visibility-toggle fix.
//
// A bar show/hide changes the workarea. The normal reconcile only computes the
// CURRENT workspace, so windows parked on other workspaces would keep the old
// size until their switch reconcile — and that reconcile unparks and sizes
// them in the SAME flush, which is the visible re-size slow apps (Electron)
// render as flicker. The phase sizes every OTHER workspace's offscreen windows
// to the new workarea while they are still parked, so the later switch is a
// pure position change.
//
// The golden workarea below is a top-bar-claimed workarea: bar height 24,
// so the workarea is 800x576 starting at y=24 (std_wa is the bar-hidden
// 800x600 at y=0). Single-window master rects on each, from the same
// formulas as the `golden` struct above.
const bar_wa: model.Rect = .{ .x = 0, .y = 24, .width = 800, .height = 576 };
// gap 8 + border 2, total_inset 20: x=8, y=24+8=32, w=800-20=780, h=576-20=556.
const bar_single: model.Rect = .{ .x = 8, .y = 32, .width = 780, .height = 556 };

test "resize_parked: sizes other workspaces' parked windows offscreen; switch unparks at that size" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    try window_state_ops.register(&fx.m, 401, model.WSId.fromIndex(0));
    try window_state_ops.register(&fx.m, 402, model.WSId.fromIndex(1));
    focus.setFocus(&fx.m, 401);
    fx.reconcile(.{}); // baseline at std_wa: 401 placed, 402 parked offscreen

    // The bar becomes visible: the claim shrinks the workarea to bar_wa.
    // resize_parked=true is what the USER toggle (setBarState) passes; the
    // fullscreen-reaction path deliberately passes false (that change is
    // local to one workspace and recomputed at every switch).
    fx.ctx.workarea = bar_wa;
    fx.rec.clear();
    fx.reconcile(.{ .resize_parked = true });

    // Current workspace: 401 re-tiles to the new workarea (moved geom, and
    // it is the winner so the raise rides along). Other workspace: 402 gets a
    // SIZE-ONLY configure — no x/y, so it stays parked offscreen while its
    // client re-renders at the new dims.
    try fx.rec.expectLen(2);
    try fx.rec.expectGeomRect(0, 401, bar_single, .above);
    try fx.rec.expectSize(1, 402, bar_single.width, bar_single.height);

    // Switch to ws1: 402 unparks. The phase already recorded the new size in
    // the ledger, so this unpark's geom carries the SAME width/height the
    // client already has — a move, not a re-size. 401 parks. 402 has never
    // been shown, so its first sight is the full map/pixel/geom+bw shape.
    fx.m.current = model.WSId.fromIndex(1);
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(4);
    try fx.rec.expectPark(0, 401);
    try fx.rec.expectMap(1, 402);
    try fx.rec.expectPixel(2, 402, unfocused_pixel);
    try fx.rec.expectGeomBw(3, 402, bar_single, cfg_bw, .above);
}

test "resize_parked: ledger dedups an unchanged target; a repeat toggle resends nothing" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    try window_state_ops.register(&fx.m, 401, model.WSId.fromIndex(0));
    try window_state_ops.register(&fx.m, 402, model.WSId.fromIndex(1));
    focus.setFocus(&fx.m, 401);
    fx.reconcile(.{}); // baseline: 401 placed, 402 parked (has_rect still false — never shown)

    fx.ctx.workarea = bar_wa;
    fx.rec.clear();
    fx.reconcile(.{ .resize_parked = true });
    try fx.rec.expectLen(2); // 401 geom + 402 size (sends despite blank ledger: size unknown)
    try fx.rec.expectSize(1, 402, bar_single.width, bar_single.height);

    // A repeat toggle with the SAME workarea: 402 was never shown, so its
    // ledger is still blank (has_rect false — the phase never flips it) and
    // the dedup cannot elide; it resends the same size. That is the correct
    // trade: one redundant idempotent configure on a rare user action, in
    // exchange for never putting a fictional geometry in the "last VISIBLE
    // geometry sent" record.
    fx.rec.clear();
    fx.reconcile(.{ .resize_parked = true });
    try fx.rec.expectLen(1);
    try fx.rec.expectSize(0, 402, bar_single.width, bar_single.height);

    // Once 402 has been SHOWN (its ledger holds a real visible rect) the
    // dedup arms: a toggle back to std_wa resizes it, and a toggle back to
    // bar_wa resizes it again — each is a real change the client must see.
    fx.m.current = model.WSId.fromIndex(1);
    fx.reconcile(.{}); // 402 shown at bar_single; ledger now has_rect
    fx.m.current = model.WSId.fromIndex(0);
    fx.reconcile(.{}); // 402 parked again, rect preserved

    fx.ctx.workarea = helpers.std_wa; // back to the bar-hidden workarea
    fx.rec.clear();
    fx.reconcile(.{ .resize_parked = true });
    try fx.rec.expectLen(2);
    try fx.rec.expectSize(1, 402, golden.single.width, golden.single.height);

    fx.rec.clear();
    fx.reconcile(.{ .resize_parked = true }); // unchanged: dedup elides 402
    try fx.rec.expectLen(0);
}

test "resize_parked: never armed (default) leaves other workspaces stale until switch" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    try window_state_ops.register(&fx.m, 401, model.WSId.fromIndex(0));
    try window_state_ops.register(&fx.m, 402, model.WSId.fromIndex(1));
    focus.setFocus(&fx.m, 401);
    fx.reconcile(.{});

    // Same workarea change, but the DEFAULT opts (the fullscreen-reaction
    // path): only the current workspace re-tiles; 402 is untouched — it will
    // be sized at its switch reconcile, which is the pre-fix flicker this
    // phase exists to remove.
    fx.ctx.workarea = bar_wa;
    fx.rec.clear();
    fx.reconcile(.{});
    try fx.rec.expectLen(1);
    try fx.rec.expectGeomRect(0, 401, bar_single, .above);
}

test "resize_parked: skips windows visible on the current workspace (multi-tag orphan)" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    try window_state_ops.register(&fx.m, 401, model.WSId.fromIndex(0));
    try window_state_ops.register(&fx.m, 402, model.WSId.fromIndex(1));
    focus.setFocus(&fx.m, 401);
    // 402 is also tagged onto the CURRENT workspace: it is visible here as a
    // multi-tag orphan (its home list is ws1's, so no placement on ws0), and
    // the current pass keeps it at its last real rect. The phase must NOT
    // resize it from its home workspace's layout — that would move a window
    // that is on screen right now.
    fx.m.store.getPtr(402).?.mask |= model.bit(model.WSId.fromIndex(0));
    fx.reconcile(.{});

    fx.ctx.workarea = bar_wa;
    fx.rec.clear();
    fx.reconcile(.{ .resize_parked = true });

    // Only 401 retiles. 402 is visible-on-current → skipped by the phase.
    try fx.rec.expectLen(1);
    try fx.rec.expectGeomRect(0, 401, bar_single, .above);
}

test "resize_parked: floating windows keep their anchor; only tiled placements resize" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    try window_state_ops.register(&fx.m, 401, model.WSId.fromIndex(0));
    try window_state_ops.register(&fx.m, 402, model.WSId.fromIndex(1));
    focus.setFocus(&fx.m, 401);
    fx.reconcile(.{});

    // 402 detaches to floating on ws1: it leaves tiled_order, so the phase's
    // placement loop (over the layout compute, which orders tiled_order)
    // never sees it. Floating geometry is anchor-owned, not workarea-owned.
    // lastRectFor is null here (402 is parked offscreen on ws1, never shown),
    // so detach takes the layout rect the ws1 compute would have assigned —
    // any anchor works; the point is that the phase must not touch it.
    model.detachTiledToFloating(&fx.m, fx.m.store.getPtr(402).?, 402, golden.single);

    fx.ctx.workarea = bar_wa;
    fx.rec.clear();
    fx.reconcile(.{ .resize_parked = true });

    // Only 401 (tiled, current) retiles. 402 is floating → no size op.
    try fx.rec.expectLen(1);
    try fx.rec.expectGeomRect(0, 401, bar_single, .above);
}

test "resize_parked: skips a workspace whose screen is covered (fullscreen occupant)" {
    if (!build_options.has_fullscreen) return error.SkipZigTest;
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    try window_state_ops.register(&fx.m, 401, model.WSId.fromIndex(0));
    try window_state_ops.register(&fx.m, 402, model.WSId.fromIndex(1));
    focus.setFocus(&fx.m, 401);
    fx.reconcile(.{});

    // 402 goes fullscreen ON ITS OWN workspace: its screen is then owned by
    // the covering occupant, whose size is ctx.screen — not the workarea —
    // so the bar toggle has nothing to resize there. The phase skips the
    // whole workspace. (toggleFullscreen captures m.current as the covering
    // target, so we must be ON ws1 when we set it.)
    fx.m.current = model.WSId.fromIndex(1);
    _ = fullscreen.toggleFullscreen(&fx.m, 402);
    fx.m.current = model.WSId.fromIndex(0);

    fx.ctx.workarea = bar_wa;
    fx.rec.clear();
    fx.reconcile(.{ .resize_parked = true });

    // 401 retiles; 402's workspace is skipped entirely (no size op).
    try fx.rec.expectLen(1);
    try fx.rec.expectGeomRect(0, 401, bar_single, .above);
}

// The border-pixel dedup the sweep and the reconcile share.
//
// The subtle case is pixel 0. A blank ledger record's `pixel` field is 0, so a
// comparison of `pixel != new` alone would elide the very first send for a
// window whose configured border colour is genuinely black -- the border would
// never be set at all. `has_rect` is what distinguishes "we know the server's
// current pixel" from "we have never sent one".
test "ledger: the border-pixel dedup does not swallow a real black border" {
    recon.init();

    // Blank record, black border: MUST send, even though the stored default
    // already reads 0.
    try testing.expect(recon.markSentBorderPixelIfChanged(900, 0));

    // Now the record exists but no visible geometry was ever sent, so the
    // stored 0 is still not an assertion about the server.
    try testing.expect(recon.markSentBorderPixelIfChanged(900, 0));

    // A real geometry send records the pixel, and from here the dedup works.
    const e = recon.sentGetOrPut(900).?;
    recon.markSentVisible(e, .{ .x = 0, .y = 0, .width = 10, .height = 10 }, 2, 0);
    try testing.expect(!recon.markSentBorderPixelIfChanged(900, 0)); // elided
    try testing.expect(recon.markSentBorderPixelIfChanged(900, 0x11223344)); // changed
    try testing.expect(!recon.markSentBorderPixelIfChanged(900, 0x11223344)); // elided
}

// Layout activation is ONE question, and "no active layout" still has to
// produce a screen. The resolved kind (enabled AND registered, as the bar's
// `contract.activeLayoutKind`) is not enough on its own: a `.tiled` entry with
// no placement is parked on first sight (invisible) and frozen at its last
// rect afterwards (piled up), so the inactive path must supply geometry
// rather than none.
test "An inactive layout floats every window at the work area" {
    var fx: Fixture = undefined;
    fx.init();
    defer fx.deinit();

    helpers.regCur(&fx.m, 201);
    helpers.regCur(&fx.m, 202);
    focus.setFocus(&fx.m, 201);

    // Baseline: the layout is active, so the engine tiles and both windows get
    // their own cell. Recorded to prove the inactive path below is a real
    // difference and not the same numbers under another name.
    fx.reconcile(.{});
    // Map precedes geometry, so find 201's first geometry op rather than
    // assuming a position.
    var tiled_rect: ?model.Rect = null;
    for (fx.rec.ops.items) |op| switch (op) {
        .configure => |c| if (c.win == 201) {
            if (c.rect) |r| tiled_rect = r;
        },
        else => {},
    };
    // If production ever regressed to NOT emitting a configure for 201 on the
    // inactive path, `tiled_rect` stays null and a force-unwrap there would
    // panic the whole test binary; assert the presence explicitly instead.
    const tiled_rect_val = tiled_rect orelse return error.MissingConfigure;
    try testing.expect(!tiled_rect_val.eql(helpers.std_wa));

    // The inactive path: same model, same windows, only the resolved flag off.
    fx.rec.clear();
    recon.init();
    fx.ctx.layout_active = false;
    fx.reconcile(.{});

    var seen: usize = 0;
    for (fx.rec.ops.items) |op| switch (op) {
        .configure => |c| {
            if (c.win != 201 and c.win != 202) continue;
            try testing.expect(c.rect != null);
            try testing.expect(c.rect.?.eql(helpers.std_wa));
            seen += 1;
        },
        .park => |w| {
            // Neither window may park: parking is the "invisible on first
            // sight" failure this path exists to prevent.
            try testing.expect(w != 201 and w != 202);
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), seen);
}

// These tests drive the sink's vtable directly, which is what "assertable"
// means here: recording every argument is what lets a test assert that hana
// grabbed the server before a fullscreen change, that it flushed, and that
// the EWMH fullscreen atom was set. The fullscreen.zig path itself still
// needs live X atoms (it returns early when they are NONE), so the
// END-TO-END transition remains untested headless and is not claimed to be.

test "record mode: EWMH set_state_atom records win, atom, and the add/remove sense" {
    var rec: Recorder = .{};
    defer rec.deinit();
    const s = rec.sink();

    s.setStateAtom(101, 7, 42, true);
    s.setStateAtom(202, 7, 42, false);

    try rec.expectLen(2);
    // The sense is the whole point of the call: `add=true` claims fullscreen,
    // `add=false` releases it, and a recorder that dropped the bool could not
    // tell an enter from an exit.
    try rec.expectEwmhFullscreen(0, 101, 42, true);
    try rec.expectEwmhFullscreen(1, 202, 42, false);
}

test "record mode: grab, flush, and ungrab_and_flush are recorded, not swallowed" {
    var rec: Recorder = .{};
    defer rec.deinit();
    const s = rec.sink();

    s.grabServer();
    s.setStateAtom(101, 7, 42, true);
    s.ungrabAndFlush();

    try rec.expectLen(3);
    try rec.expectGrab(0);
    try rec.expectEwmhFullscreen(1, 101, 42, true);
    try rec.expectUngrab(2);
}

test "record mode: a bare flush is distinguishable from a grab" {
    // Flush and grab are separate ops and must stay so: a sink that records
    // neither op cannot tell "hana flushed" from "hana grabbed".
    var rec: Recorder = .{};
    defer rec.deinit();
    const s = rec.sink();

    s.flush();
    s.flush();
    s.grabServer();

    try rec.expectLen(3);
    try rec.expectFlush(0);
    try rec.expectFlush(1);
    try rec.expectGrab(2);
}
