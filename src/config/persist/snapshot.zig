//! Last-good config source and re-exec snapshot.

const std = @import("std");
const log = std.log.scoped(.snapshot);

pub fn runtimeFile(alloc: std.mem.Allocator, base: []const u8, ext: []const u8) ![]u8 {
    if (std.c.getenv("XDG_RUNTIME_DIR")) |dir|
        return std.fmt.allocPrint(alloc, "{s}/{s}{s}", .{ std.mem.span(dir), base, ext });
    return std.fmt.allocPrint(alloc, "/tmp/{s}-{d}{s}", .{ base, std.os.linux.getuid(), ext });
}

pub const restricted_file_mode: u32 = 0o600;

pub const DefaultSource = enum { user, fallback };

const GoodSource = struct { path: []u8, is_dir: bool, files: []SourceFile };

const SourceFile = struct { path: []u8, stamp: ?FileStamp = null };

const FileStamp = struct { size: u64, mtime: i96 };

fn dupeSourceFiles(allocator: std.mem.Allocator, items: []const []const u8) ![]SourceFile {
    const out = try allocator.alloc(SourceFile, items.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |f| allocator.free(f.path);
        allocator.free(out);
    }
    for (items, 0..) |item, i| {
        out[i] = .{ .path = try allocator.dupe(u8, item) };
        done = i + 1;
    }
    return out;
}

fn freeSourceFiles(allocator: std.mem.Allocator, files: []SourceFile) void {
    for (files) |f| allocator.free(f.path);
    allocator.free(files);
}

var last_good_source: ?GoodSource = null;

fn sameSourceList(a: []const SourceFile, b: []const SourceFile) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x.path, y.path)) return false;
    }
    return true;
}

pub fn rememberGoodSource(allocator: std.mem.Allocator, path: []const u8, is_dir: bool, read_paths: []const []const u8) void {
    const duped = allocator.dupe(u8, path) catch return;
    const files = dupeSourceFiles(allocator, read_paths) catch {
        allocator.free(duped);
        return;
    };
    if (last_good_source) |g| {
        // Carry stamps over for an unchanged source so reload skips snapshot writes.
        const same = g.is_dir == is_dir and std.mem.eql(u8, g.path, path) and sameSourceList(g.files, files);
        if (same) {
            for (files, g.files) |*nf, of| nf.stamp = of.stamp;
        }
        allocator.free(g.path);
        freeSourceFiles(allocator, g.files);
    }
    last_good_source = .{ .path = duped, .is_dir = is_dir, .files = files };
}

pub fn deinitGoodSource(allocator: std.mem.Allocator) void {
    if (last_good_source) |g| {
        allocator.free(g.path);
        freeSourceFiles(allocator, g.files);
    }
    last_good_source = null;
}

fn snapshotDirPath(allocator: std.mem.Allocator) ![]u8 {
    return runtimeFile(allocator, "hana-config", "");
}

pub fn reexecSnapshotPathZ() ?[:0]const u8 {
    const snap = snapshotDirPath(std.heap.c_allocator) catch return null;
    defer std.heap.c_allocator.free(snap);
    const io = std.Options.debug_io;
    const d = std.Io.Dir.openDirAbsolute(io, snap, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var it = d.iterate();
    if ((it.next(io) catch null) == null) return null;
    return std.heap.c_allocator.dupeSentinel(u8, snap, 0) catch null;
}

fn deleteTreeAbsolute(io: std.Io, abs_path: []const u8) void {
    const base = std.fs.path.basename(abs_path);
    const parent = std.fs.path.dirname(abs_path) orelse return;
    if (base.len == 0) return;
    var d = std.Io.Dir.openDirAbsolute(io, parent, .{}) catch return;
    defer d.close(io);
    // Best-effort cleanup of a staging/snapshot directory; the next snapshot
    // write recreates it, so a failed delete only leaves stale bytes behind.
    d.deleteTree(io, base) catch {};
}

const SnapFile = struct { rel: []const u8, stamp: FileStamp };

fn relativeTo(allocator: std.mem.Allocator, root: []const u8, path: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, path, root)) return null;
    if (path.len <= root.len) return null;
    if (!std.fs.path.isSep(root[root.len - 1]) and !std.fs.path.isSep(path[root.len])) return null;
    var rel = path[root.len..];
    while (rel.len != 0 and std.fs.path.isSep(rel[0])) rel = rel[1..];
    if (rel.len == 0) return null;
    // Reject dot components so a snapshot path cannot escape the staging tree.
    var components = std.mem.splitScalar(u8, rel, std.fs.path.sep);
    while (components.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return null;
    }
    return try allocator.dupe(u8, rel);
}

fn snapshotCurrent(io: std.Io, allocator: std.mem.Allocator, snap: []const u8, files: []const SnapFile, prev: []const SourceFile) bool {
    if (prev.len != files.len) return false;
    for (prev, files) |p, f| {
        const a = p.stamp orelse return false;
        if (a.size != f.stamp.size or a.mtime != f.stamp.mtime) return false;
    }
    var d = std.Io.Dir.openDirAbsolute(io, snap, .{ .iterate = true }) catch return false;
    defer d.close(io);
    var w = d.walk(allocator) catch return false;
    defer w.deinit();
    var seen: std.ArrayList([]const u8) = .empty;
    while (w.next(io) catch return false) |entry| {
        if (entry.kind == .directory) continue;
        const path = allocator.dupe(u8, entry.path) catch return false;
        seen.append(allocator, path) catch return false;
    }
    if (seen.items.len != files.len) return false;
    for (files) |f| {
        var found = false;
        for (seen.items) |s| {
            if (std.mem.eql(u8, s, f.rel)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

pub fn refreshSnapshot(allocator: std.mem.Allocator) void {
    const g = last_good_source orelse return;
    const io = std.Options.debug_io;
    const snap = snapshotDirPath(allocator) catch |e| {
        log.err("Snapshot: cannot resolve the snapshot path ({s}); keeping the previous snapshot", .{@errorName(e)});
        return;
    };
    defer allocator.free(snap);
    if (std.mem.eql(u8, g.path, snap)) return;
    if (g.files.len == 0) {
        deleteTreeAbsolute(io, snap);
        return;
    }

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const sa = scratch.allocator();

    const root = if (g.is_dir) g.path else (std.fs.path.dirname(g.path) orelse ".");
    var files: std.ArrayList(SnapFile) = .empty;
    for (g.files) |f| {
        const rel = (relativeTo(sa, root, f.path) catch |e| {
            log.err("Snapshot: cannot relativize '{s}' ({s}); keeping the previous snapshot", .{ f.path, @errorName(e) });
            return;
        }) orelse {
            log.warn("Snapshot: '{s}' is outside '{s}'; not freezing it", .{ f.path, root });
            continue;
        };
        files.append(sa, .{ .rel = rel, .stamp = undefined }) catch {
            log.err("Snapshot: out of memory; keeping the previous snapshot", .{});
            return;
        };
    }
    if (files.items.len == 0) return;

    const src = std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch |e| {
        log.err("Snapshot: cannot open the config root '{s}' ({s}); keeping the previous snapshot", .{ root, @errorName(e) });
        return;
    };
    defer src.close(io);

    for (files.items) |*f| {
        const st = src.statFile(io, f.rel, .{}) catch |e| {
            log.err("Snapshot: cannot stat '{s}' ({s}); keeping the previous snapshot", .{ f.rel, @errorName(e) });
            return;
        };
        f.stamp = .{ .size = st.size, .mtime = st.mtime.nanoseconds };
    }
    if (snapshotCurrent(io, sa, snap, files.items, g.files)) return;

    const staging = std.fmt.allocPrint(sa, "{s}.new", .{snap}) catch {
        log.err("Snapshot: out of memory; keeping the previous snapshot", .{});
        return;
    };
    const backup = std.fmt.allocPrint(sa, "{s}.old", .{snap}) catch {
        log.err("Snapshot: out of memory; keeping the previous snapshot", .{});
        return;
    };
    deleteTreeAbsolute(io, staging);
    deleteTreeAbsolute(io, backup);
    if (!writeSnapshot(io, src, staging, files.items)) {
        deleteTreeAbsolute(io, staging);
        log.err("Snapshot: copy failed (staging '{s}'); keeping the previous snapshot", .{staging});
        return;
    }
    // Swap beside the old snapshot; restore it if installing the new one fails.
    const had_old = if (std.Io.Dir.openDirAbsolute(io, snap, .{})) |d| blk: {
        d.close(io);
        break :blk true;
    } else |_| false;
    if (had_old) {
        std.Io.Dir.renameAbsolute(snap, backup, io) catch |e| {
            deleteTreeAbsolute(io, staging);
            log.err("Snapshot: cannot move the previous snapshot aside ({s}); keeping it", .{@errorName(e)});
            return;
        };
    }
    std.Io.Dir.renameAbsolute(staging, snap, io) catch |e| {
        if (had_old) {
            std.Io.Dir.renameAbsolute(backup, snap, io) catch |restore_err|
                log.err("Snapshot: cannot restore the previous snapshot ({s})", .{@errorName(restore_err)});
        }
        deleteTreeAbsolute(io, staging);
        log.err("Snapshot: cannot install the new snapshot ({s}); keeping the previous snapshot", .{@errorName(e)});
        return;
    };
    if (had_old) deleteTreeAbsolute(io, backup);

    if (files.items.len == g.files.len) {
        for (g.files, files.items) |*sf, f| sf.stamp = f.stamp;
    }
}

fn writeSnapshot(io: std.Io, src: std.Io.Dir, staging: []const u8, files: []const SnapFile) bool {
    std.Io.Dir.createDirAbsolute(io, staging, .default_dir) catch return false;
    var dest = std.Io.Dir.openDirAbsolute(io, staging, .{ .iterate = true }) catch return false;
    defer dest.close(io);
    for (files) |f| {
        std.Io.Dir.copyFile(src, f.rel, dest, f.rel, io, .{ .make_path = true, .replace = true }) catch return false;
    }
    return true;
}
