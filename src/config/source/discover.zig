//! Config discovery: bounded file reads, one-level includes, and search paths.

const std = @import("std");
const log = std.log.scoped(.discover);
const parser = @import("parser");
const parse_value = @import("value");
const composed = @import("composed");

pub const max_file_bytes = 1024 * 1024;

pub const max_config_files = 128;
const max_total_config_bytes = 8 * 1024 * 1024;

pub const ReadSet = struct { paths: std.ArrayList([]const u8) = .empty, bytes: usize = 0 };

const read_growth_initial_bytes = 64 * 1024;

pub fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const io = std.Options.debug_io;
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| {
        if (err == error.FileNotFound) log.info("Not found: {s}", .{path});
        return err;
    };
    defer file.close(io);
    // Procfs/sysfs/pipes report size 0 while carrying content.
    const stat: ?std.Io.File.Stat = file.stat(io) catch null;
    const known_size: usize = if (stat) |st| size: {
        if (st.size > max_file_bytes) return error.FileTooLarge;
        break :size @intCast(st.size);
    } else 0;

    // One spare byte past stat size lets an unchanged file hit EOF without shrinking.
    const initial: usize = if (known_size > 0) known_size + 1 else read_growth_initial_bytes;
    var buf = try allocator.alloc(u8, initial);
    errdefer allocator.free(buf);
    var total: usize = 0;
    while (true) {
        if (total == buf.len) {
            if (buf.len > max_file_bytes) return error.FileTooLarge;
            buf = try allocator.realloc(buf, buf.len * 2);
        }
        const n = try file.readPositionalAll(io, buf[total..], total);
        if (n == 0) break;
        total += n;
    }
    if (total > max_file_bytes) return error.FileTooLarge;
    if (total == buf.len) return buf;
    return allocator.realloc(buf, total);
}

pub fn parseTomlFile(allocator: std.mem.Allocator, path: []const u8) !?ParsedToml {
    const raw = try readFileAlloc(allocator, path);
    if (raw.len == 0) return null;
    return .{ .doc = try parser.parse(allocator, raw, path), .bytes = raw.len };
}

pub const ParsedToml = struct { doc: parser.Document, bytes: usize };

pub fn mergeAndRecord(allocator: std.mem.Allocator, dst: *parser.Document, read: *ReadSet, doc: *const parser.Document, bytes: usize, path: []const u8, comptime msg: []const u8) !void {
    if (read.bytes + bytes > max_total_config_bytes) {
        log.err("Config load exceeds {d}KB across all files (at '{s}'); refusing to continue. " ++
            "Split the config, or raise max_total_config_bytes.", .{ max_total_config_bytes / 1024, path });
        return error.TooManyConfigBytes;
    }
    read.bytes += bytes;
    try parser.mergeDocumentsInto(allocator, dst, doc);
    log.info(msg, .{path});
    try read.paths.append(allocator, path);
}

fn parseAndMerge(allocator: std.mem.Allocator, dst: *parser.Document, read: *ReadSet, path: []const u8, comptime msg: []const u8) !?parser.Document {
    if (read.paths.items.len >= max_config_files) {
        log.err("Config load reads more than {d} files (at '{s}'); refusing to continue. " ++
            "A config dir or include list that large is almost certainly not a config.", .{ max_config_files, path });
        return error.TooManyConfigFiles;
    }
    // Included files warn-and-skip so bad config never crashes the WM.
    const parsed = parseTomlFile(allocator, path) catch |err| {
        dst.had_errors = true;
        log.warn("Skipping '{s}': {}", .{ path, err });
        return null;
    };
    const owned = parsed orelse {
        log.info("Skipping empty file: {s}", .{path});
        return null;
    };
    try mergeAndRecord(allocator, dst, read, &owned.doc, owned.bytes, path, msg);
    return owned.doc;
}

pub fn mergeIncludes(allocator: std.mem.Allocator, dst: *parser.Document, src_doc: *parser.Document, read: *ReadSet, dir_path: []const u8) !void {
    dst.root.markConsumed("include");
    const inc_val = src_doc.root.get("include") orelse return;
    const includes = inc_val.asArray() orelse {
        log.warn("include must be an array of .toml paths; ignoring", .{});
        return;
    };
    for (includes) |item| {
        const rel = parse_value.asScalar(item, []const u8) orelse {
            log.warn("include entries must be strings; skipping", .{});
            continue;
        };
        if (!std.mem.endsWith(u8, rel, ".toml")) {
            log.warn("include '{s}': path must end in .toml; skipping", .{rel});
            continue;
        }
        const abs = try std.fs.path.join(allocator, &.{ dir_path, rel });
        var inc_doc = (try parseAndMerge(allocator, dst, read, abs, "Merged (include): {s}")) orelse continue;
        if (inc_doc.root.get("include")) |_| {
            log.warn("{s}: nested 'include' inside an included file is not " ++ "supported; its include list is skipped", .{abs});
        }
    }
}

fn sliceLessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn discoverDirNames(allocator: std.mem.Allocator, dir_path: []const u8) !std.ArrayList([]u8) {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    {
        const io = std.Options.debug_io;
        var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound or err == error.NotDir)
                log.info("Config dir not found: {s}", .{dir_path});
            return err;
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .directory) continue;
            if (!std.mem.endsWith(u8, entry.name, ".toml")) continue;
            if (std.mem.eql(u8, entry.name, "fallback.toml")) continue;
            const name = try allocator.dupe(u8, entry.name);
            names.append(allocator, name) catch |err| {
                allocator.free(name);
                return err;
            };
        }
    }
    if (names.items.len == 0) {
        log.info("No .toml files in config dir: {s}", .{dir_path});
        return error.FileNotFound;
    }
    std.sort.heap([]u8, names.items, {}, sliceLessThan);
    return names;
}

pub const entry_file = "config.toml";

pub fn warnInertSiblings(allocator: std.mem.Allocator, dir_path: []const u8, read: *const ReadSet) void {
    // Missing/empty directory means there is nothing to warn about.
    var names = discoverDirNames(allocator, dir_path) catch return;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    for (names.items) |name| {
        if (std.mem.eql(u8, name, entry_file)) continue;
        // Best-effort diagnostic: OOM skips this warning, not the load.
        const abs = std.fs.path.join(allocator, &.{ dir_path, name }) catch continue;
        defer allocator.free(abs);
        var consumed = false;
        for (read.paths.items) |p| {
            if (std.mem.eql(u8, p, abs)) {
                consumed = true;
                break;
            }
        }
        if (consumed) continue;
        log.warn("'{s}' is not loaded; add it to {s}'s include list", .{ abs, entry_file });
    }
}

pub fn warnEntrylessDir(allocator: std.mem.Allocator, dir_path: []const u8) void {
    // Missing/empty directory means there is no entryless-dir warning to log.
    var names = discoverDirNames(allocator, dir_path) catch return;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    log.warn("Config dir '{s}' has no {s}; ignoring its {d} .toml file(s)", .{ dir_path, entry_file, names.items.len });
}

const silent_missing = [_]anyerror{ error.FileNotFound, error.NotDir };

pub fn isFatalLoadError(err: anyerror) bool {
    return switch (err) {
        error.ConfigParseFailed, error.TooManyConfigFiles, error.TooManyConfigBytes, error.InvalidConfig => true,
        else => false,
    };
}

pub fn tryLoadOrWarn(loader: LoadFn, allocator: std.mem.Allocator, path: []const u8, comptime err_msg: []const u8) !?composed.Config {
    return loader(allocator, path) catch |err| {
        if (isFatalLoadError(err)) return err;
        for (silent_missing) |e| if (err == e) return null;
        log.warn(err_msg, .{ path, err });
        return null;
    };
}

pub const SearchPaths = struct {
    xdg_dir: []u8,
    local_dir: []u8,
    xdg_file: []u8,
    local_file: []u8,

    pub fn deinit(self: SearchPaths, allocator: std.mem.Allocator) void {
        allocator.free(self.xdg_dir);
        allocator.free(self.local_dir);
        allocator.free(self.xdg_file);
        allocator.free(self.local_file);
    }
};

// Loader callbacks are an open seam over config sources; failures surface
// through tryLoadOrWarn, which only suppresses a small fatal/missing set.
pub const LoadFn = *const fn (std.mem.Allocator, []const u8) anyerror!composed.Config;

pub const search_order = [_]SearchLoc{ .xdg_dir, .local_dir, .xdg_file, .local_file };

pub const SearchLoc = enum { xdg_dir, local_dir, xdg_file, local_file };

pub fn configHome(buf: []u8, xdg: ?[]const u8, home: []const u8) ![]const u8 {
    if (xdg) |x| {
        if (x.len != 0) return std.fmt.bufPrint(buf, "{s}", .{x}) catch error.NameTooLong;
    }
    if (home.len != 0 and home[home.len - 1] == '/')
        return std.fmt.bufPrint(buf, "{s}.config", .{home}) catch error.NameTooLong;
    return std.fmt.bufPrint(buf, "{s}/.config", .{home}) catch error.NameTooLong;
}

pub fn searchPaths(allocator: std.mem.Allocator) !SearchPaths {
    const home: []const u8 = if (std.c.getenv("HOME")) |h| blk: {
        const s = std.mem.span(h);
        break :blk if (s.len == 0) "/" else s;
    } else blk: {
        log.warn("HOME is unset; the config search falls back to /.config/hana and ./config", .{});
        break :blk "/";
    };
    const xdg_config_home: ?[]const u8 = if (std.c.getenv("XDG_CONFIG_HOME")) |ch| blk: {
        const s = std.mem.span(ch);
        break :blk if (s.len == 0) null else s;
    } else null;
    var ch_buf: [std.fs.max_path_bytes]u8 = undefined;
    const config_home = try configHome(&ch_buf, xdg_config_home, home);
    var xdg_buf: [std.fs.max_path_bytes]u8 = undefined;
    const xdg_dir = try allocator.dupe(u8, try std.fmt.bufPrint(&xdg_buf, "{s}/hana", .{config_home}));
    errdefer allocator.free(xdg_dir);

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.CurrentWorkingDirectoryUnlinked;
    const cwd = std.mem.sliceTo(&cwd_buf, 0);
    const local_dir = try std.fs.path.join(allocator, &.{ cwd, "config" });
    errdefer allocator.free(local_dir);

    const xdg_file = try std.fs.path.join(allocator, &.{ xdg_dir, entry_file });
    errdefer allocator.free(xdg_file);
    const local_file = try std.fs.path.join(allocator, &.{ cwd, entry_file });
    return .{ .xdg_dir = xdg_dir, .local_dir = local_dir, .xdg_file = xdg_file, .local_file = local_file };
}
