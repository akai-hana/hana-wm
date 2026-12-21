//! Keybind grammar and parsing into Actions.

const std = @import("std");
const keymap = @import("keymap");
const log = std.log.scoped(.binds);
const masks = @import("masks");
const parser = @import("parser");
const types = @import("types");
const action_names = @import("action_names");

const max_modifier_key_bytes = 16;
const max_key_name_bytes = 64;
const mod_map = std.StaticStringMap(u16).initComptime(.{
    .{ "super", masks.mod_super },
    .{ "mod4", masks.mod_super },
    .{ "alt", masks.mod_alt },
    .{ "mod1", masks.mod_alt },
    .{ "control", masks.mod_control },
    .{ "ctrl", masks.mod_control },
    .{ "shift", masks.mod_shift },
});

const mouse_button_map = std.StaticStringMap(u8).initComptime(.{
    .{ "button1", 1 }, .{ "left_click", 1 },   .{ "leftclick", 1 },
    .{ "button2", 2 }, .{ "middle_click", 2 }, .{ "middleclick", 2 },
    .{ "button3", 3 }, .{ "right_click", 3 },  .{ "rightclick", 3 },
    .{ "button4", 4 }, .{ "scroll_up", 4 },    .{ "scrollup", 4 },
    .{ "button5", 5 }, .{ "scroll_down", 5 },  .{ "scrolldown", 5 },
});

const GlobEntry = struct {
    key: []const u8,
    ws_idx: u16,
    owned: bool,
};
const max_glob_expansion: usize = 256;

fn singleGlobEntry(allocator: std.mem.Allocator, key: []const u8) ![]GlobEntry {
    const e = try allocator.alloc(GlobEntry, 1);
    e[0] = .{ .key = key, .ws_idx = 0, .owned = false };
    return e;
}

fn appendExpandedEntry(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(GlobEntry),
    prefix: []const u8,
    suffix: []const u8,
    token: []const u8,
) !void {
    if (entries.items.len >= max_glob_expansion) return;
    const k = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ prefix, token, suffix });
    entries.append(allocator, .{ .key = k, .ws_idx = @intCast(entries.items.len + 1), .owned = true }) catch |err| {
        allocator.free(k);
        return err;
    };
}

fn expandRangeToken(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(GlobEntry),
    key_pattern: []const u8,
    prefix: []const u8,
    suffix: []const u8,
    t: []const u8,
) !void {
    // Count in u16 so endpoint 0xFF cannot overflow the loop counter.
    const start: u16 = t[0];
    const end: u16 = t[2];
    if (start > end) {
        log.warn("Keybind glob '{s}': descending range '{c}-{c}', skipping", .{ key_pattern, t[0], t[2] });
        return;
    }
    var ch = start;
    while (ch <= end) : (ch += 1) {
        const c: u8 = @intCast(ch);
        try appendExpandedEntry(allocator, entries, prefix, suffix, &.{c});
    }
}

fn expandGlobKeys(allocator: std.mem.Allocator, key_pattern: []const u8) ![]GlobEntry {
    const lbrace = std.mem.indexOfScalar(u8, key_pattern, '{') orelse
        return singleGlobEntry(allocator, key_pattern);
    const rbrace = std.mem.indexOfScalarPos(u8, key_pattern, lbrace + 1, '}') orelse {
        log.warn("Keybind glob missing closing '}}' in '{s}', treating as literal", .{key_pattern});
        return singleGlobEntry(allocator, key_pattern);
    };
    const prefix = key_pattern[0..lbrace];
    const suffix = key_pattern[rbrace + 1 ..];
    const inner = key_pattern[lbrace + 1 .. rbrace];

    var entries: std.ArrayList(GlobEntry) = .empty;
    errdefer {
        for (entries.items) |e| if (e.owned) allocator.free(e.key);
        entries.deinit(allocator);
    }

    var it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |token| {
        const t = std.mem.trim(u8, token, " \t");
        if (t.len == 0) continue;
        if (t.len == 3 and t[1] == '-') try expandRangeToken(allocator, &entries, key_pattern, prefix, suffix, t) else try appendExpandedEntry(allocator, &entries, prefix, suffix, t);
    }
    if (entries.items.len == 0) {
        entries.deinit(allocator);
        return singleGlobEntry(allocator, key_pattern);
    }
    return try entries.toOwnedSlice(allocator);
}

fn resolveAndParseAction(
    allocator: std.mem.Allocator,
    cmd: []const u8,
    ws_idx: u16,
    kill_placeholder: ?[]const u8,
) !types.Action {
    const effective: []const u8 = if (kill_placeholder) |kp| blk: {
        if (std.mem.indexOf(u8, cmd, "{kill}") != null)
            break :blk try std.mem.replaceOwned(u8, allocator, cmd, "{kill}", kp);
        break :blk cmd;
    } else cmd;
    defer if (effective.ptr != cmd.ptr) allocator.free(effective);
    if (ws_idx > 0 and action_names.workspace_action_bases.has(effective)) {
        const ws_str = try std.fmt.allocPrint(allocator, "{s}_{d}", .{ effective, ws_idx });
        defer allocator.free(ws_str);
        return action_names.parseAction(allocator, ws_str);
    }
    return action_names.parseAction(allocator, effective);
}

fn actionFromValue(
    allocator: std.mem.Allocator,
    value: parser.Value,
    ws_idx: u16,
    kill: ?[]const u8,
) !?types.Action {
    return switch (value) {
        .array => |arr| {
            const items = arr.list.items;
            if (items.len == 0) return null;
            var acts: std.ArrayList(types.Action) = .empty;
            errdefer {
                for (acts.items) |*a| a.deinit(allocator);
                acts.deinit(allocator);
            }
            for (items) |elem| {
                const cmd = elem.asScalar([]const u8) orelse continue;
                var act = try resolveElement(allocator, cmd, ws_idx, kill);
                acts.append(allocator, act) catch |err| {
                    act.deinit(allocator);
                    return err;
                };
            }
            if (acts.items.len == 0) {
                acts.deinit(allocator);
                return null;
            }
            if (acts.items.len == 1) {
                const only = acts.items[0];
                acts.deinit(allocator);
                return only;
            }
            return .{ .sequence = try acts.toOwnedSlice(allocator) };
        },
        .string => |command| try resolveElement(allocator, command, ws_idx, kill),
        else => null,
    };
}

fn containsSyncExec(a: *const types.Action) bool {
    switch (a.*) {
        .sequence => |acts| {
            for (acts) |*s| {
                if (s.* == .exec) return true;
                if (containsSyncExec(s)) return true;
            }
        },
        .parallel => |acts| {
            for (acts) |*s| {
                if (containsSyncExec(s)) return true;
            }
        },
        else => {},
    }
    return false;
}

// A `+` separates parallel actions only when whitespace sits on at least one side.
fn parallelSepAt(cmd: []const u8, i: usize) bool {
    if (cmd[i] != '+') return false;
    if (i > 0 and (cmd[i - 1] == ' ' or cmd[i - 1] == '\t')) return true;
    if (i + 1 < cmd.len and (cmd[i + 1] == ' ' or cmd[i + 1] == '\t')) return true;
    return false;
}

fn splitParallel(allocator: std.mem.Allocator, cmd: []const u8, out: *std.ArrayList([]const u8)) !usize {
    var start: usize = 0;
    var n_sep: usize = 0;
    for (cmd, 0..) |c, i| if (c == '+' and parallelSepAt(cmd, i)) {
        n_sep += 1;
        const frag = std.mem.trim(u8, cmd[start..i], " \t");
        if (frag.len > 0) try out.append(allocator, frag);
        start = i + 1;
    };
    const tail = std.mem.trim(u8, cmd[start..], " \t");
    if (tail.len > 0) try out.append(allocator, tail);
    return n_sep;
}

fn resolveElement(
    allocator: std.mem.Allocator,
    cmd: []const u8,
    ws_idx: u16,
    kill: ?[]const u8,
) !types.Action {
    var frags: std.ArrayList([]const u8) = .empty;
    defer frags.deinit(allocator);
    const n_sep = try splitParallel(allocator, cmd, &frags);
    if (n_sep == 0) return resolveAndParseAction(allocator, cmd, ws_idx, kill);
    if (frags.items.len <= 1)
        return resolveAndParseAction(allocator, if (frags.items.len == 1) frags.items[0] else cmd, ws_idx, kill);

    var group: std.ArrayList(types.Action) = .empty;
    errdefer {
        for (group.items) |*a| a.deinit(allocator);
        group.deinit(allocator);
    }
    for (frags.items) |frag| {
        var act = try resolveAndParseAction(allocator, frag, ws_idx, kill);
        group.append(allocator, act) catch |err| {
            act.deinit(allocator);
            return err;
        };
    }
    return .{ .parallel = try group.toOwnedSlice(allocator) };
}

fn resolveModPlaceholder(
    allocator: std.mem.Allocator,
    key: []const u8,
    mod_placeholder: ?[]const u8,
) ![]const u8 {
    if (mod_placeholder) |mod|
        if (std.ascii.startsWithIgnoreCase(key, "mod+"))
            return try std.fmt.allocPrint(allocator, "{s}+{s}", .{ mod, key["mod+".len..] });
    return key;
}

pub fn parseKeybindings(allocator: std.mem.Allocator, doc: *parser.Document, cfg: *types.CoreConfig) !void {
    const section = doc.getSection(types.section_binds) orelse doc.getSection(types.section_binds_alt) orelse return;
    var mod_placeholder: ?[]const u8 = null;
    var kill_placeholder: ?[]const u8 = null;
    var iter = section.orderedIterator();
    while (iter.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key, "Mod")) {
            mod_placeholder = entry.value.asScalar([]const u8);
            continue;
        }
        if (std.ascii.eqlIgnoreCase(entry.key, "kill")) {
            kill_placeholder = entry.value.asScalar([]const u8);
            continue;
        }
        const glob_entries = try expandGlobKeys(allocator, entry.key);
        defer {
            for (glob_entries) |ge| if (ge.owned) allocator.free(ge.key);
            allocator.free(glob_entries);
        }
        for (glob_entries) |ge| {
            const keybind_str: []const u8 = try resolveModPlaceholder(allocator, ge.key, mod_placeholder);
            defer if (keybind_str.ptr != ge.key.ptr) allocator.free(keybind_str);
            var action = try actionFromValue(allocator, entry.value, ge.ws_idx, kill_placeholder) orelse continue;
            const bind = parseBindString(keybind_str) catch |err| {
                log.warn("Failed to parse keybind '{s}': {}", .{ keybind_str, err });
                action.deinit(allocator);
                continue;
            };
            if (containsSyncExec(&action)) {
                log.warn("Keybind '{s}': a `,`-sequence exec step blocks the WM until the command exits (bounded, but avoid long-running commands here)", .{keybind_str});
            }
            switch (bind) {
                .mouse => |mb| cfg.mouse_bindings.append(allocator, .{ .modifiers = mb.modifiers, .button = mb.button, .action = action }) catch |err| {
                    action.deinit(allocator);
                    return err;
                },
                .keyboard => |kb| cfg.keybindings.append(allocator, .{ .modifiers = kb.modifiers, .keysym = kb.keysym, .action = action }) catch |err| {
                    action.deinit(allocator);
                    return err;
                },
            }
        }
    }
}

const BindResult = union(enum) {
    keyboard: struct { modifiers: u16, keysym: u32 },
    mouse: struct { modifiers: u16, button: u8 },
};

fn parseBindString(str: []const u8) !BindResult {
    var modifiers: u16 = 0;
    var keysym: ?u32 = null;
    var button: ?u8 = null;
    var parts = std.mem.splitScalar(u8, str, '+');
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        var lowered_buf: [max_modifier_key_bytes]u8 = undefined;
        const lowered = types.lowerSlice(max_modifier_key_bytes, &lowered_buf, trimmed);
        const mod: ?u16 = if (lowered) |l| mod_map.get(l) else null;
        if (mod) |m| {
            modifiers |= m;
        } else if (mouse_button_map.get(lowered orelse "")) |btn| {
            if (button != null) return error.MultipleButtons;
            button = btn;
        } else {
            if (button != null) return error.AmbiguousBinding;
            if (keysym != null) return error.MultipleKeys;
            keysym = try keyNameToKeysym(trimmed);
        }
    }
    if (button) |b| {
        if (keysym != null) return error.AmbiguousBinding;
        return .{ .mouse = .{ .modifiers = modifiers, .button = b } };
    }
    return .{ .keyboard = .{ .modifiers = modifiers, .keysym = keysym orelse return error.NoKeysym } };
}

fn keyNameToKeysym(name: []const u8) !u32 {
    if (name.len >= max_key_name_bytes) return error.KeyNameTooLong;
    var buf: [max_key_name_bytes]u8 = undefined;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const keysym = keymap.keysymFromName(&buf);
    return if (keysym == keymap.XKB_KEY_NoSymbol) error.UnknownKeyName else keysym;
}
