//! Persist module round-trip tests. The save wire format and the
//! model-level restore path are xcb-free, so they run headless; the full
//! save-on-quit / adopt-on-exec cycle needs the live X connection and is
//! covered end-to-end by the restore harness scenario.
//!
//! `loadToGlobal` installs a process-lifetime global (`loaded_parsed`) with no
//! public free, so this suite loads state through `std.heap.page_allocator`:
//! the module-held parse is then untracked by the per-test leak check (it is
//! intentionally held for the whole process in production).
//!
//! `save` is called with the leak-checking `testing` allocator: the JSON
//! buffer the core/process/session.zig save path allocates must be freed
//! there, and a leak of it surfaces here as leaked bytes -- so the tracking
//! allocator doubles as a regression guard for that class of leak.

const std = @import("std");
const testing = std.testing;

// Some restore/save paths log warn-level diagnostics; the vendored test
// runner captures std.log output into the diagnostics bag instead of
// printing, so this stays quiet on success.
const model = @import("model");
const window_state_ops = @import("window_state_ops");
const focus = @import("focus");
const session = @import("session");
const scratch = @import("scratch");
const helpers = @import("helpers");

const page_alloc = std.heap.page_allocator;

/// A deterministic, non-trivial model: three tiled windows spread over two
/// workspaces plus one floating window, with focus, reordered tiled order and
/// custom workspace params and per-workspace runtime viewport state.
fn buildFixtureModel(m: *model.Model) !void {
    // Register 2 before 1 so ws0's tiled order is [2, 1] without calling the
    // tiling engine's reorderTiled (this headless core test must compile and
    // run with src/tiling/ absent).
    try window_state_ops.register(m, 2, model.WSId.fromIndex(0));
    try window_state_ops.register(m, 1, model.WSId.fromIndex(0));
    try window_state_ops.register(m, 3, model.WSId.fromIndex(1));
    focus.setFocus(m, 1);
    _ = try m.store.put(4, .{
        .mask = model.bit(model.WSId.fromIndex(0)),
        .anchor = .{ .floating = .{ .x = 5, .y = 6, .width = 100, .height = 80 } },
    });

    m.current = model.WSId.fromIndex(1);
    m.all_view_active = true;
    m.ws[0].params.kind = 1;
    m.ws[0].params.primary_width = 0.6;
    m.ws[0].params.primary_count = 2;
    m.ws[1].params.kind = 2;
    m.ws[1].params.viewport_offset = -1;
    // The all-view owns a separate params record; give it values that differ
    // from every workspace so the round trip proves it is not borrowed.
    m.all_view_params = .{ .kind = 3, .primary_width = 0.75, .primary_count = 3 };
    m.all_view_params_seeded = true;
}

/// The window id set the restore path expects to see again (adoption would
/// re-register these after a re-exec). Window 4 floats and is deliberately
/// absent -- like a window that did not survive the re-exec.
fn registerSurvivors(m: *model.Model) !void {
    try window_state_ops.register(m, 1, model.WSId.fromIndex(0));
    try window_state_ops.register(m, 2, model.WSId.fromIndex(0));
    try window_state_ops.register(m, 3, model.WSId.fromIndex(1));
}

test "F10: save/load keeps every window record and workspace field" {
    var src = helpers.makeModel();
    try buildFixtureModel(&src);

    // Per-test tmpDir; TmpFile.cleanup removes the file with its dir.
    var f = try scratch.TmpFile.init("roundtrip.hana-state");
    defer f.deinit();
    try f.write("");
    try session.save(testing.allocator, &src, f.path());

    try testing.expect(session.loadToGlobal(page_alloc, f.path()));

    const recorded = session.loaded().?;
    // loadToGlobal's own version gate already rejected the wrong-version file;
    // the round-trip record must carry the (internal, non-pub) version value.
    try testing.expect(recorded.version > 0);
    try testing.expectEqual(@as(u8, 1), recorded.current);
    try testing.expectEqual(@as(?model.WindowId, 1), recorded.focused);
    try testing.expect(recorded.all_view_active);
    try testing.expect(recorded.all_view_params_seeded);
    try testing.expectEqual(@as(u8, 3), recorded.all_view_params.kind);
    try testing.expectEqual(@as(f32, 0.75), recorded.all_view_params.primary_width);
    try testing.expectEqual(@as(u8, 3), recorded.all_view_params.primary_count);

    // Store keys persist in sorted order: 1, 2, 3, 4.
    try testing.expectEqual(@as(usize, 4), recorded.windows.len);
    const w1 = recorded.windows[0];
    try testing.expectEqual(@as(model.WindowId, 1), w1.win);
    try testing.expectEqual(@as(model.Mask, model.bit(model.WSId.fromIndex(0))), w1.mask);
    try testing.expect(@backingInt(w1.anchor) == @backingInt(model.BaseMode.tiled));
    try testing.expect(w1.presence == .present);
    try testing.expect(w1.covering_ws == null);
    try testing.expectEqual(@as(model.WindowId, 3), recorded.windows[2].win);
    try testing.expectEqual(@as(model.WindowId, 4), recorded.windows[3].win);
    try testing.expect(@backingInt(recorded.windows[3].anchor) == @backingInt(model.BaseMode.floating));
    const fr = recorded.windows[3].anchor.floating;
    try testing.expectEqual(@as(i32, 5), fr.x);
    try testing.expectEqual(@as(i32, 6), fr.y);
    try testing.expectEqual(@as(i32, 100), fr.width);
    try testing.expectEqual(@as(i32, 80), fr.height);

    // Workspace records carry params, tiled order and mru.
    const ws0 = recorded.workspaces[0];
    try testing.expectEqual(@as(u8, 1), ws0.params.kind);
    try testing.expectEqual(@as(f32, 0.6), ws0.params.primary_width);
    try testing.expectEqual(@as(u8, 2), ws0.params.primary_count);
    try testing.expectEqualSlices(model.WindowId, &.{ 2, 1 }, ws0.tiled);
    try testing.expectEqualSlices(model.WindowId, &.{1}, ws0.mru);
    const ws1 = recorded.workspaces[1];
    try testing.expectEqual(@as(u8, 2), ws1.params.kind);
    try testing.expectEqual(@as(i32, -1), ws1.params.viewport_offset);
    try testing.expectEqualSlices(model.WindowId, &.{3}, ws1.tiled);
}

test "F10: loadToGlobal rejects a corrupt file and a bad version" {
    // Each file gets its own tmpDir.
    var bad = try scratch.TmpFile.init("corrupt");
    defer bad.deinit();
    try bad.write("not json at all");

    // Failure path must not touch the retained parse: the global before each
    // rejected attempt is the state the WM keeps. Asserting against session.loaded()
    // here makes "a failed load leaves the last good state intact" an actual
    // invariant rather than a hope.
    const retained = session.loaded();

    try testing.expect(!session.loadToGlobal(page_alloc, bad.path()));
    try testing.expect(session.loaded() == retained);

    var wrong_version = try scratch.TmpFile.init("wrong_version");
    defer wrong_version.deinit();
    try wrong_version.write("{ \"version\": 9999, \"current\": 0, \"windows\": [] }");

    try testing.expect(!session.loadToGlobal(page_alloc, wrong_version.path()));
    try testing.expect(session.loaded() == retained);

    // A complete record that omits the version field is not implicitly
    // current: the version gate must reject it rather than guess.
    const BareWs = struct {
        params: model.LayoutParams = .{},
        tiled: []const u32,
        mru: []const u32,
    };
    const NoVersion = struct {
        current: u8,
        focused: ?u32,
        all_view_active: bool,
        workspaces: [model.max_workspaces]BareWs,
        windows: []const session.WindowRecord,
    };
    var bare_ws: [model.max_workspaces]BareWs = undefined;
    for (&bare_ws) |*w| w.* = .{ .tiled = &.{}, .mru = &.{} };
    const no_version = NoVersion{
        .current = 0,
        .focused = null,
        .all_view_active = false,
        .workspaces = bare_ws,
        .windows = &.{},
    };
    var no_version_file = try scratch.TmpFile.init("missing_version");
    defer no_version_file.deinit();
    {
        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        try std.json.Stringify.value(no_version, .{}, &aw.writer);
        try aw.writer.flush();
        try no_version_file.write(aw.written());
    }
    try testing.expect(!session.loadToGlobal(page_alloc, no_version_file.path()));
    try testing.expect(session.loaded() == retained);

    // A missing path is not an error, just a clean "nothing to restore". The
    // path sits inside a real (merely unwritten) temp dir, so "missing" is
    // exercised as an absent FILE rather than an absent directory.
    var missing = try scratch.TmpFile.init("missing");
    defer missing.deinit();

    try testing.expect(!session.loadToGlobal(page_alloc, missing.path()));
    try testing.expect(session.loaded() == retained);
}

test "F10: applyModelLevel restores focus, workspace state and every membership" {
    var src = helpers.makeModel();
    try buildFixtureModel(&src);

    var f = try scratch.TmpFile.init("apply");
    defer f.deinit();
    try session.save(testing.allocator, &src, f.path());
    try testing.expect(session.loadToGlobal(page_alloc, f.path()));

    // The re-exec'd process redisovers its old windows and registers them
    // before the persisted model level is applied back.
    var restored = helpers.makeModel();
    try registerSurvivors(&restored);

    session.applyModelLevel(&restored);

    try testing.expectEqual(model.WSId.fromIndex(1), restored.current);
    try testing.expectEqual(@as(?model.WindowId, 1), restored.focused);
    try testing.expect(restored.all_view_active);
    try testing.expectEqualSlices(model.WindowId, &.{ 2, 1 }, restored.ws[0].tiled_order.constSlice());
    try testing.expectEqualSlices(model.WindowId, &.{1}, restored.ws[0].focus_mru.constSlice());
    try testing.expectEqualSlices(model.WindowId, &.{3}, restored.ws[1].tiled_order.constSlice());
    try testing.expectEqual(@as(u8, 1), restored.ws[0].params.kind);
    try testing.expectEqual(@as(f32, 0.6), restored.ws[0].params.primary_width);
    try testing.expectEqual(@as(u8, 2), restored.ws[0].params.primary_count);
    try testing.expectEqual(@as(u8, 2), restored.ws[1].params.kind);
    try testing.expectEqual(@as(i32, -1), restored.ws[1].params.viewport_offset);
    // The view's own record survives beside the workspace params.
    try testing.expect(restored.all_view_params_seeded);
    try testing.expectEqual(@as(u8, 3), restored.all_view_params.kind);
    try testing.expectEqual(@as(f32, 0.75), restored.all_view_params.primary_width);
    try testing.expectEqual(@as(u8, 3), restored.all_view_params.primary_count);

    // Membership fully reconstructed: every window has a home workspace and
    // sits in exactly one tiled order / presence list.
    try testing.expectEqual(model.WSId.fromIndex(0), model.findHome(&restored, 1).?);
    try testing.expectEqual(model.WSId.fromIndex(0), model.findHome(&restored, 2).?);
    try testing.expectEqual(model.WSId.fromIndex(1), model.findHome(&restored, 3).?);
    try testing.expect(model.visibleOn(&restored, 1, model.findHome(&restored, 1).?));
    try testing.expect(model.visibleOn(&restored, 2, model.findHome(&restored, 2).?));
    try testing.expect(model.visibleOn(&restored, 3, model.findHome(&restored, 3).?));
}

test "F10: applyModelLevel seeds an unseeded all-view from the current workspace" {
    // A version-5 file written before the view owned its params parses with
    // `seeded = false`; an active view must then adopt the current workspace,
    // exactly as a fresh session's first toggle does.
    var src = helpers.makeModel();
    try buildFixtureModel(&src);
    src.all_view_params = .{};
    src.all_view_params_seeded = false;
    src.ws[1].params.primary_width = 0.35;

    var f = try scratch.TmpFile.init("apply_allview_seed");
    defer f.deinit();
    try session.save(testing.allocator, &src, f.path());
    try testing.expect(session.loadToGlobal(page_alloc, f.path()));

    var restored = helpers.makeModel();
    try registerSurvivors(&restored);
    session.applyModelLevel(&restored);

    try testing.expect(restored.all_view_active);
    try testing.expect(restored.all_view_params_seeded);
    try testing.expectEqual(@as(f32, 0.35), restored.all_view_params.primary_width);
}

test "F10: applyModelLevel leaves an unseeded inactive all-view unseeded" {
    // With the view off, the first entry must still adopt whatever workspace
    // is current THEN -- so restore must not mark it seeded early.
    var src = helpers.makeModel();
    try buildFixtureModel(&src);
    src.all_view_active = false;
    src.all_view_params = .{};
    src.all_view_params_seeded = false;

    var f = try scratch.TmpFile.init("apply_allview_inactive");
    defer f.deinit();
    try session.save(testing.allocator, &src, f.path());
    try testing.expect(session.loadToGlobal(page_alloc, f.path()));

    var restored = helpers.makeModel();
    try registerSurvivors(&restored);
    session.applyModelLevel(&restored);

    try testing.expect(!restored.all_view_active);
    try testing.expect(!restored.all_view_params_seeded);
}

test "F10: a pre-all-view state file (no view fields) restores and seeds on entry" {
    // The literal upgrade path: a file written BEFORE the all-view owned its
    // params. The new fields are additive with defaults, so this must parse --
    // no hand-built "seeded = false" struct, an actual old-shaped file.
    const OldWs = struct {
        params: model.LayoutParams,
        tiled: []const u32,
        mru: []const u32,
    };
    const OldState = struct {
        version: u32 = 5,
        current: u8,
        focused: ?u32,
        all_view_active: bool,
        workspaces: [model.max_workspaces]OldWs,
        windows: []const session.WindowRecord,
    };

    var workspaces: [model.max_workspaces]OldWs = undefined;
    for (&workspaces) |*w| w.* = .{ .params = .{}, .tiled = &.{}, .mru = &.{} };
    // The view was active on workspace 2, whose params the seed must adopt.
    workspaces[1].params.primary_width = 0.35;
    const old = OldState{
        .current = 1,
        .focused = null,
        .all_view_active = true,
        .workspaces = workspaces,
        .windows = &.{},
    };

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try std.json.Stringify.value(old, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.flush();
    try testing.expect(std.mem.indexOf(u8, aw.written(), "all_view_params") == null);

    var f = try scratch.TmpFile.init("pre_allview_fields");
    defer f.deinit();
    try f.write(aw.written());
    try testing.expect(session.loadToGlobal(page_alloc, f.path()));

    // Parsed with the defaults: unseeded, view params untouched.
    const recorded = session.loaded().?;
    try testing.expect(!recorded.all_view_params_seeded);
    try testing.expectEqual(@as(f32, 0.5), recorded.all_view_params.primary_width);

    // The active view then seeds from the workspace it was entered on.
    var restored = helpers.makeModel();
    session.applyModelLevel(&restored);
    try testing.expect(restored.all_view_active);
    try testing.expect(restored.all_view_params_seeded);
    try testing.expectEqual(@as(f32, 0.35), restored.all_view_params.primary_width);
}

test "F10: applyModelLevel clears focus when the persisted focused window is gone" {
    var src = helpers.makeModel();
    try buildFixtureModel(&src);
    // Focus was on the floating window 4, which does not survive restore.
    src.focused = 4;

    var f = try scratch.TmpFile.init("apply_missing_focus");
    defer f.deinit();
    try session.save(testing.allocator, &src, f.path());
    try testing.expect(session.loadToGlobal(page_alloc, f.path()));

    var restored = helpers.makeModel();
    try registerSurvivors(&restored);
    restored.focused = 1; // stale focus the restore must clear

    session.applyModelLevel(&restored);
    try testing.expectEqual(@as(?model.WindowId, null), restored.focused);
}

test "F10: applyModelLevel drops duplicate tiled_order and mru entries" {
    var src = helpers.makeModel();
    try buildFixtureModel(&src);

    // A corrupt or hand-edited handoff can list the same window twice. The
    // restore path must keep one seat per list, not make findHome lie.
    try testing.expect(src.ws[0].tiled_order.append(1));
    try testing.expect(src.ws[0].tiled_order.append(2));
    try testing.expect(src.ws[0].focus_mru.append(1));

    var f = try scratch.TmpFile.init("apply_dupes");
    defer f.deinit();
    try session.save(testing.allocator, &src, f.path());
    try testing.expect(session.loadToGlobal(page_alloc, f.path()));

    var restored = helpers.makeModel();
    try registerSurvivors(&restored);
    session.applyModelLevel(&restored);

    try testing.expectEqualSlices(model.WindowId, &.{ 2, 1 }, restored.ws[0].tiled_order.constSlice());
    try testing.expectEqualSlices(model.WindowId, &.{1}, restored.ws[0].focus_mru.constSlice());
}

test "F10: applyModelLevel leaves minimized (parked) windows out of tiled_order" {
    var src = helpers.makeModel();
    try buildFixtureModel(&src);

    // Minimize window 2 exactly as the minimize module does: drop its tiled
    // slot and mark it parked while leaving the tiled anchor in place. The
    // saved file therefore lists only window 1 on ws0.
    const e = src.store.getPtr(2).?;
    model.removeValue(&src.ws[0].tiled_order, 2);
    e.presence = .parked;

    var f = try scratch.TmpFile.init("apply_parked");
    defer f.deinit();
    try session.save(testing.allocator, &src, f.path());
    try testing.expect(session.loadToGlobal(page_alloc, f.path()));

    var restored = helpers.makeModel();
    try registerSurvivors(&restored);
    // Adoption replays minimize's ext blob, which re-parks the window before
    // the persisted model level is applied.
    restored.store.getPtr(2).?.presence = .parked;

    session.applyModelLevel(&restored);

    // The parked window keeps no layout slot: re-listing it would make the
    // tiling layout reserve space for a window that is not on screen.
    try testing.expect(model.findHome(&restored, 2) == null);
    try testing.expectEqualSlices(model.WindowId, &.{1}, restored.ws[0].tiled_order.constSlice());
    try testing.expectEqualSlices(model.WindowId, &.{3}, restored.ws[1].tiled_order.constSlice());
}

// The per-window blob header stamps a variable-length CLAIMANT NAME, not a
// 2-byte REGISTRY ORDINAL: an ordinal is a position in a build-generated
// list, so deleting or reordering an unrelated module renumbers everything
// after it and a saved session's fast path then points at a different
// module. Both formats are pinned here -- the name header, and that an
// ordinal-stamped blob is still read rather than silently dropped.

// DecodeExt is the ONE reader the header format has, so every header fact is
// pinned through it directly: claimant, payload offset, and legacy ordinal
// all come from one parse and are asserted together.

test "ext header: a name-stamped blob round-trips claimant and payload" {
    const name = "minimize";
    const body = [_]u8{ 0x5A, 1, 2, 3, 4 };
    const header_len = 2 + name.len;
    // The exact shape the save path writes.
    var blob: [header_len + body.len]u8 = undefined;
    blob[0] = session.ext_format_version;
    blob[1] = @as(u8, @intCast(name.len));
    @memcpy(blob[2..header_len], name);
    @memcpy(blob[header_len..], &body);

    const h = session.decodeExt(&blob);
    try testing.expectEqualStrings(name, h.claimed_name.?);
    // The payload starts right after the name: an off-by-one here would hand a
    // module a blob whose magic byte is the name's first byte, which is
    // exactly the silent non-claim the stamp was meant to avoid.
    try testing.expectEqualSlices(u8, &body, h.payload);
    try testing.expect(h.legacy_ordinal == null);
}

test "ext header: truncated, foreign, and unstamped blobs never slice out of bounds" {
    // Claims a 200-byte name in a 3-byte header.
    const lying = [_]u8{ session.ext_format_version, 200, 'x' };
    const h_lying = session.decodeExt(&lying);
    try testing.expectEqual(@as(?[]const u8, null), h_lying.claimed_name);
    try testing.expectEqualSlices(u8, &lying, h_lying.payload);
    // Too short to hold a version byte at all.
    const one = [_]u8{session.ext_format_version};
    try testing.expectEqualSlices(u8, &one, session.decodeExt(&one).payload);
    try testing.expectEqualSlices(u8, &[_]u8{}, session.decodeExt(&[_]u8{}).payload);
    // A future format we do not know: no header interpretation, and the
    // caller falls back to passing the bytes through whole.
    const future = [_]u8{ 99, 1, 2 };
    const h_fut = session.decodeExt(&future);
    try testing.expectEqualSlices(u8, &future, h_fut.payload);
    try testing.expectEqual(@as(?[]const u8, null), h_fut.claimed_name);
    try testing.expectEqual(@as(?usize, null), h_fut.legacy_ordinal);
}

test "ext header: a legacy ordinal-stamped blob still resolves" {
    // What the previous format wrote: [version=1][ordinal][payload].
    const legacy = [_]u8{ session.ext_format_version_ordinal, 2, 0x5A, 0xFF };
    const h_legacy = session.decodeExt(&legacy);
    try testing.expectEqual(@as(?usize, 2), h_legacy.legacy_ordinal);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x5A, 0xFF }, h_legacy.payload);
    try testing.expectEqual(@as(?[]const u8, null), h_legacy.claimed_name);
    // A name-stamped blob must NOT be read as a legacy ordinal: byte 1 is the
    // name LENGTH there, so conflating the two would send "minimize" to
    // registry slot 8. The length byte is authoritative, which is the
    // property worth pinning.
    const modern = [_]u8{ session.ext_format_version, 8, 'm', 'i', 'n', 'i', 'm', 'i', 'z', 'e', 0x5A };
    const h_modern = session.decodeExt(&modern);
    try testing.expect(h_modern.legacy_ordinal == null);
    try testing.expectEqualStrings("minimize", h_modern.claimed_name.?);
    try testing.expectEqualSlices(u8, &[_]u8{0x5A}, h_modern.payload);
}

test "decodeExt passes an unrecognized blob through whole" {
    // A foreign/truncated header has no interpretation, so the payload must be
    // the WHOLE blob -- this is the graceful degrade that lets an unclaimed or
    // future-format blob still reach the module scan.
    const future = [_]u8{ 99, 1, 2 };
    const h = session.decodeExt(&future);
    try testing.expectEqualSlices(u8, &future, h.payload);
    try testing.expectEqual(@as(?[]const u8, null), h.claimed_name);
    try testing.expectEqual(@as(?usize, null), h.legacy_ordinal);

    const lying = [_]u8{ session.ext_format_version, 200, 'x' };
    const h2 = session.decodeExt(&lying);
    try testing.expectEqualSlices(u8, &lying, h2.payload);
    try testing.expectEqual(@as(?[]const u8, null), h2.claimed_name);

    const empty = [_]u8{};
    try testing.expectEqualSlices(u8, &empty, session.decodeExt(&empty).payload);
}
