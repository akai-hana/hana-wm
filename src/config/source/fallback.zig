//! Terminal auto-detection, embedded fallback TOML, and shared PATH probing.

const std = @import("std");
const log = std.log.scoped(.fallback);
const fallback_toml = @import("fallback_toml");

const probe_order = [_][]const u8{ "/usr/bin", "/usr/local/bin", "/bin" };

const probe_set = std.StaticStringMap(void).initComptime(blk: {
    var kvs: [probe_order.len]struct { []const u8, void } = undefined;
    for (probe_order, 0..) |dir, i| kvs[i] = .{ dir, {} };
    break :blk kvs;
});

pub fn dirIterator(env_val: []const u8) DirIterator {
    return .{ .path_it = std.mem.splitScalar(u8, env_val, ':') };
}

const DirIterator = struct {
    path_it: std.mem.SplitIterator(u8, .scalar),
    common_idx: usize = 0,

    pub fn next(self: *DirIterator) ?[]const u8 {
        if (self.common_idx < probe_order.len) {
            const dir = probe_order[self.common_idx];
            self.common_idx += 1;
            return dir;
        }
        while (self.path_it.next()) |dir| {
            if (dir.len == 0) continue;
            if (probe_set.has(dir)) continue;
            return dir;
        }
        return null;
    }
};

pub fn exeInDir(buf: []u8, dir: []const u8, name: []const u8) bool {
    const full_path = std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ dir, name }, 0) catch return false;
    const st = std.Io.Dir.cwd().statFile(std.Options.debug_io, full_path, .{}) catch return false;
    if (st.kind != .file) return false;
    const rc: isize = @bitCast(std.os.linux.faccessat(
        std.os.linux.AT.FDCWD,
        full_path,
        std.posix.X_OK,
        0,
    ));
    return rc == 0;
}

const terminals = [_][]const u8{
    "ghostty",
    "alacritty",
    "kitty",
    "wezterm",
    "foot",
    "st",
    "urxvt",
    "rxvt",
    "xterm",
    "konsole",
    "gnome-terminal",
    "xfce4-terminal",
    "mate-terminal",
    "lxterminal",
    "terminator",
};

const fallback_terminal = "xterm";

pub fn detectTerminal() []const u8 {
    for (terminals) |cmd| {
        if (isCommandAvailable(cmd)) {
            log.info("Detected terminal: {s}", .{cmd});
            return cmd;
        }
    }
    log.warn("No preferred terminal found, using '{s}'", .{fallback_terminal});
    return fallback_terminal;
}

fn isCommandAvailable(command: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_env = std.mem.span(std.c.getenv("PATH") orelse return false);
    var dir_it = dirIterator(path_env);
    while (dir_it.next()) |dir| {
        if (exeInDir(&buf, dir, command)) return true;
    }
    return false;
}

pub fn getFallbackToml() ?[]const u8 {
    const content = fallback_toml.content;
    return if (content.len == 0) null else content;
}
