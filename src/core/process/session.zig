//! Pure serialize/deserialize of WM model state to a temp file for re-exec
//! hand-off; X11-free, arena-based loading, JSON wire format over shadow
//! records with feature-owned extension blobs.

const std = @import("std");
const build_options = @import("build_options");
const config_mod = @import("config");
const core = @import("core");
const log = std.log.scoped(.session);
const model = @import("model");
const snapshot = @import("snapshot");
const layout = @import("layout_provider").provider;
const port = @import("layout_port");
const pipeline_mod = @import("pipeline");
const window_mods = @import("window_modules").modules;

const MAX_WS = model.max_workspaces;

/// Wire-format revision of the restore file; failed or older revisions are
/// rejected in loadToGlobal, never migrated. Bumped only for a BREAKING record
/// change; additive fields keep the version. The per-blob header is versioned
/// separately (`ext_format_version`).
const handoff_version: u32 = 5;

/// Per-window feature blob header format:
/// `[ext_format_version][name length][module name][payload]`.
pub const ext_format_version: u8 = 2;

/// One blob's decoded header. `decodeExt` is the ONLY place the on-disk header
/// format is interpreted, so format changes happen there alone.
const ExtHeader = struct {
    /// Bytes after the header; equals `blob` verbatim when unrecognized.
    payload: []const u8,
    claimed_name: ?[]const u8,
    legacy_ordinal: ?usize,
};

/// Decodes a stored ext blob's header. A foreign or truncated header yields
/// `payload = blob` -- passed through whole.
pub fn decodeExt(blob: []const u8) ExtHeader {
    const miss = ExtHeader{ .payload = blob, .claimed_name = null, .legacy_ordinal = null };
    if (blob.len < 2) return miss;
    switch (blob[0]) {
        ext_format_version => {
            const len = 2 + @as(usize, blob[1]);
            if (blob.len < len) return miss;
            return .{ .payload = blob[len..], .claimed_name = blob[2..len], .legacy_ordinal = null };
        },
        // Legacy ordinal header [version=1][ordinal]: still read so parked
        // windows in a v5 session file are adopted, not silently dropped.
        ext_format_version_ordinal => return .{ .payload = blob[2..], .claimed_name = null, .legacy_ordinal = blob[1] },
        else => return miss,
    }
}

const max_stamped_name_len: usize = 255;
pub const ext_format_version_ordinal: u8 = 1;
const max_restore_bytes = 1 << 20;

/// Per-window record: identity + anchor, matched by XID during adoption.
pub const WindowRecord = struct {
    win: u32,
    mask: model.Mask,
    anchor: model.BaseMode,
    presence: model.Presence = .present,
    covering_ws: ?model.WSId = null,
    ext: ?[]const u8 = null,
};

const WsRecord = struct {
    params: model.LayoutParams,
    tiled: []const u32,
    mru: []const u32,
};

const StateFile = struct {
    version: u32,
    current: u8,
    focused: ?u32,
    all_view_active: bool,
    /// Defaulted so a version-5 file written before the view owned its params
    /// still parses; restore then seeds it from the entered workspace.
    all_view_params: model.LayoutParams = .{},
    all_view_params_seeded: bool = false,
    workspaces: [MAX_WS]WsRecord,
    windows: []const WindowRecord,
};

/// Parsed restore file, if loadToGlobal succeeded. Its arena holds every slice
/// the records reference; freed and replaced by the next loadToGlobal.
var loaded_parsed: ?std.json.Parsed(StateFile) = null;

pub fn defaultStatePath(alloc: std.mem.Allocator) ![]u8 {
    return snapshot.runtimeFile(alloc, "hana-restore", ".json");
}

/// Cold-boot housekeeping: adoption is gated on `restart.restore_env` (set only
/// by `execNext`), so without that gate a restore file is a crash leftover.
/// XIDs may have been recycled, so no boot ever adopts it -- discard, once.
pub fn discardOrphan(alloc: std.mem.Allocator) void {
    const path = defaultStatePath(alloc) catch |err| {
        log.warn("handoff: no restore path ({s}); skipping orphan cleanup", .{@errorName(err)});
        return;
    };
    defer alloc.free(path);
    std.Io.Dir.deleteFileAbsolute(std.Options.debug_io, path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            log.warn("handoff: could not remove leftover restore file ({s}): {s}", .{ path, @errorName(err) });
            return;
        },
    };
    log.info("handoff: discarded restore file left by a session that did not exit cleanly ({s})", .{path});
}

/// One save session's flat records; owner allocations live here so one deinit
/// covers success and partial-built error paths.
const Snapshot = struct {
    allocator: std.mem.Allocator,
    windows: []WindowRecord,
    workspaces: [MAX_WS]WsRecord,
    ws_filled: usize,

    fn deinit(self: *Snapshot) void {
        for (self.windows) |r| {
            if (r.ext) |blob| self.allocator.free(blob);
        }
        self.allocator.free(self.windows);
        for (self.workspaces[0..self.ws_filled]) |r| {
            self.allocator.free(r.tiled);
            self.allocator.free(r.mru);
        }
    }
};

fn saveSnapshot(allocator: std.mem.Allocator, m: *const model.Model) !Snapshot {
    var snap: Snapshot = .{
        .allocator = allocator,
        .windows = try allocator.alloc(WindowRecord, m.store.count()),
        .workspaces = undefined,
        .ws_filled = 0,
    };
    errdefer snap.deinit();

    var widx: usize = 0;
    var it = m.store.iterator();
    while (it.next()) |item| : (widx += 1) {
        // Opaque feature blob: first module (registry order) returning bytes
        // claims the window; the blob is stamped with its stable name.
        var blob: ?[]const u8 = null;
        for (window_mods, 0..) |mod, idx| {
            if (mod.serializeWindow) |f| {
                if (f(m, item.key, allocator)) |body| {
                    blob = try stampBlob(allocator, mod.name, idx, body);
                    break;
                }
            }
        }
        snap.windows[widx] = .{
            .win = item.key,
            .mask = item.val.mask,
            .anchor = item.val.anchor,
            .presence = item.val.presence,
            .covering_ws = item.val.covering_ws,
            .ext = blob,
        };
    }

    for (&m.ws, 0..) |*s, i| {
        const tiled = try allocator.dupe(u32, s.tiled_order.constSlice());
        errdefer allocator.free(tiled);
        const mru = try allocator.dupe(u32, s.focus_mru.constSlice());
        snap.workspaces[i] = .{ .params = s.params, .tiled = tiled, .mru = mru };
        snap.ws_filled = i + 1;
    }
    // The loader reads the whole fixed-size workspace array; a short fill is a bug.
    std.debug.assert(snap.ws_filled == MAX_WS);
    return snap;
}

/// Stamps a module's serialized extension with its stable name/header and
/// returns an allocator-owned blob. Consumes `body`.
fn stampBlob(
    allocator: std.mem.Allocator,
    mod_name: []const u8,
    idx: usize,
    body: []const u8,
) ![]const u8 {
    if (mod_name.len > max_stamped_name_len) {
        log.warn(
            "handoff: module name '{s}' is {} bytes, over the {} byte stamp limit; not stamping this window",
            .{ mod_name, mod_name.len, max_stamped_name_len },
        );
        return body;
    }
    if (mod_name.len == 0) {
        // Cannot happen (the generated registry rejects an empty name at compile
        // time); an unstamped blob still degrades to the magic-byte scan.
        log.warn(
            "handoff: module #{} serializes windows but has no name; stamping an unnamed header (adoption will fall back to the magic-byte scan)",
            .{idx},
        );
    }
    const header_len = 2 + mod_name.len;
    const wrapped = allocator.alloc(u8, header_len + body.len) catch |err| {
        allocator.free(body);
        return err;
    };
    defer allocator.free(body);
    wrapped[0] = ext_format_version;
    wrapped[1] = @intCast(mod_name.len);
    @memcpy(wrapped[2..header_len], mod_name);
    @memcpy(wrapped[header_len..], body);
    return wrapped;
}

/// Writes `bytes` to `path` atomically through a temp sibling + rename so a
/// crash mid-save never leaves a truncated restore file behind.
fn atomicWrite(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const io = std.Options.debug_io;
    // Pid-qualified: two instances racing one temp path could have the loser's
    // unlink delete the winner's in-flight file.
    const tmp = try std.fmt.allocPrint(allocator, "{s}.{d}.tmp", .{ path, std.os.linux.getpid() });
    defer allocator.free(tmp);
    // Exclusive, no-follow create: a planted symlink/hardlink at the temp path
    // would redirect the write. A stale temp from a crashed run is removed once.
    const file = blk: {
        const attempt = createExclusive(io, tmp) catch |err| switch (err) {
            error.PathAlreadyExists => {
                std.Io.Dir.deleteFileAbsolute(io, tmp) catch {};
                break :blk try createExclusive(io, tmp);
            },
            else => return err,
        };
        break :blk attempt;
    };
    errdefer std.Io.Dir.deleteFileAbsolute(io, tmp) catch {};
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    // Flush BEFORE the rename: rename is atomic w.r.t. the NAME, not the DATA.
    try file.sync(io);
    // POSIX rename replaces the name while the fd stays open; close lands after.
    try std.Io.Dir.renameAbsolute(tmp, path, io);
}

fn createExclusive(io: std.Io, path: []const u8) !std.Io.File {
    return std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .permissions = @fromBackingInt(@intCast(snapshot.restricted_file_mode)) });
}

/// Serializes the live model to `path`. Any error aborts the re-exec and keeps
/// running.
pub fn save(allocator: std.mem.Allocator, m: *const model.Model, path: []const u8) !void {
    var snap = try saveSnapshot(allocator, m);
    defer snap.deinit();
    // Snapshot OWNS duped records + blobs; StateFile is the pure wire value.
    const state = StateFile{
        .version = handoff_version,
        .current = @intCast(m.current.index),
        .focused = m.focused,
        .all_view_active = m.all_view_active,
        .all_view_params = m.all_view_params,
        .all_view_params_seeded = m.all_view_params_seeded,
        .workspaces = snap.workspaces,
        .windows = snap.windows,
    };
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try std.json.Stringify.value(state, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.flush();
    try atomicWrite(allocator, path, aw.written());
}

/// Parses the restore file into the module-global `loaded_parsed`. Returns false
/// (after a warn) on any failure so boot proceeds without restore.
pub fn loadToGlobal(allocator: std.mem.Allocator, path: []const u8) bool {
    const raw = std.Io.Dir.readFileAlloc(
        std.Io.Dir.cwd(),
        std.Options.debug_io,
        path,
        allocator,
        std.Io.Limit.limited(max_restore_bytes),
    ) catch |err| {
        log.warn("handoff: no usable restore file ({s}); booting fresh", .{@errorName(err)});
        return false;
    };
    defer allocator.free(raw);

    var parsed = std.json.parseFromSlice(StateFile, allocator, raw, .{}) catch {
        log.warn("handoff: restore file unparseable; booting fresh", .{});
        return false;
    };
    if (parsed.value.version != handoff_version) {
        const ver = parsed.value.version;
        parsed.deinit();
        log.warn("handoff: unsupported restore version {}; booting fresh", .{ver});
        return false;
    }
    if (loaded_parsed) |old| old.deinit();
    const p = parsed.value;
    loaded_parsed = parsed;
    log.info("handoff: loaded session state ({} windows, {d} workspaces)", .{ p.windows.len, p.workspaces.len });
    return true;
}

pub fn loaded() ?*const StateFile {
    if (loaded_parsed) |*p| return &p.value;
    return null;
}

/// The degraded-restore fallback layout kind: active config's default layout
/// name resolved against the provider's registry, else index 0.
fn resumableDefaultKind() u8 {
    if (comptime !build_options.has_tiling) return port.default_kind;
    const layout_name = core.getState().config.tiling.defaultLayout();
    return pipeline_mod.defaultIndexForLayoutName(config_mod.canonicalLayoutName(layout_name));
}

/// Clears `list` and repopulates it from `src`, skipping unregistered windows
/// and honoring `cap`.
fn restoreMembers(list: anytype, src: []const u32, m: *const model.Model, cap: usize) void {
    list.clear();
    for (src) |w| {
        if (!m.store.has(w)) continue;
        if (list.len >= cap) break;
        if (list.indexOfScalar(w) != null) continue;
        _ = list.append(w);
    }
}

/// Enforces single membership at the file boundary: a window already seated on
/// an earlier workspace keeps that seat; later duplicates are dropped.
fn dropAlreadyListed(list: anytype, earlier: []const model.WsState) void {
    var i: usize = 0;
    while (i < list.len) {
        const w = list.constSlice()[i];
        const dup = for (earlier) |*ws| {
            if (ws.tiled_order.indexOfScalar(w) != null) break true;
        } else false;
        if (dup) list.orderedRemove(i) else i += 1;
    }
}

/// Validates one restored params record against the live layout registry:
/// unknown kinds fall back to the config default loudly; variant_idx clamps to
/// the reported count.
fn restoreLayoutParams(p: *model.LayoutParams) void {
    const restored = layout.status(p.kind);
    if (restored.active) {
        const vc = restored.variant_count;
        if (p.variant_idx >= vc) {
            log.warn(
                "handoff: clamping restored variant_idx {} to {} (layout '{}' exposes {} variant(s))",
                .{ p.variant_idx, vc -| 1, p.kind, vc },
            );
            p.variant_idx = vc -| 1;
        }
        return;
    }
    if (layout.count > 0) {
        const fallback = resumableDefaultKind();
        log.warn(
            "handoff: restoring persisted layout kind {} which no longer resolves ({} registered); using default kind {}",
            .{ p.kind, layout.count, fallback },
        );
        p.kind = fallback;
        p.variant_idx = 0;
    }
}

/// Restores model-level fields after the adoption phase registered surviving
/// windows.
pub fn applyModelLevel(m: *model.Model) void {
    const f = loaded() orelse return;

    // Restore model-authoritative covering intent (presence + covering_ws).
    for (f.windows) |r| {
        if (r.covering_ws == null and r.presence != .covering) continue;
        const e = m.store.getPtr(r.win) orelse continue;
        if (r.presence == .covering) e.presence = .covering;
        if (r.covering_ws) |cws| e.covering_ws = cws;
    }

    if (f.current < MAX_WS) m.current = model.WSId.fromIndex(f.current);
    m.all_view_active = f.all_view_active;
    // Focus is authoritative: clear it when the persisted focus is absent or
    // its window did not survive.
    m.focused = null;
    if (f.focused) |w| {
        if (m.store.has(w)) m.focused = w;
    }

    for (&m.ws, 0..) |*s, i| {
        const r = &f.workspaces[i];
        s.params = r.params;
        restoreLayoutParams(&s.params);
        restoreMembers(&s.tiled_order, r.tiled, m, model.max_tiled_per_ws);
        dropAlreadyListed(&s.tiled_order, m.ws[0..i]);
        restoreMembers(&s.focus_mru, r.mru, m, model.mru_capacity);
    }

    m.all_view_params = f.all_view_params;
    m.all_view_params_seeded = f.all_view_params_seeded;
    if (m.all_view_params_seeded) {
        restoreLayoutParams(&m.all_view_params);
    } else if (m.all_view_active) {
        m.seedAllViewParams();
    }

    // Membership repair: re-append any base-tiled member the file did not list.
    // A PARKED window is the exception: minimize deliberately drops its slot and
    // its ext blob re-parks it during adoption.
    var it = m.store.iterator();
    while (it.next()) |row| {
        const e = row.val;
        if (e.anchor != .tiled) continue;
        if (e.presence == .parked) continue;
        if (model.findHome(m, row.key) != null) continue;
        // Seat it where the user is looking when tagged there, else lowest tagged ws.
        const seat = model.preferredSeat(e.*, m.current) orelse continue;
        if (m.ws[seat.index].tiled_order.len >= model.max_tiled_per_ws) continue;
        _ = m.ws[seat.index].tiled_order.append(row.key);
    }
}
