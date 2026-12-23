//! Action-name grammar and auto_terminal substitution.

const std = @import("std");
const max_workspace_command_1based = types.max_workspace_number_1based + 1;
const fallback = @import("fallback");
const log = std.log.scoped(.action_names);
const types = @import("types");

var cached_terminal: ?[]const u8 = null;

fn resolveAutoTerminal(allocator: std.mem.Allocator) ![]const u8 {
    if (cached_terminal == null) cached_terminal = fallback.detectTerminal();
    return allocator.dupe(u8, cached_terminal.?);
}

const action_entries = [_]struct { key: []const u8, action: types.Action }{
    .{ .key = "close", .action = .{ .close_window = {} } },
    .{ .key = "kill", .action = .{ .close_window = {} } },
    .{ .key = "fullscreen", .action = .{ .toggle_fullscreen = {} } },
    .{ .key = "minimize", .action = .{ .minimize_window = {} } },
    .{ .key = "prompt", .action = .{ .toggle_prompt = {} } },
    .{ .key = "toggle_layout", .action = .{ .cycle_layout = .forward } },
    .{ .key = "toggle_layout_reverse", .action = .{ .cycle_layout = .reverse } },
    .{ .key = "increase_master", .action = .{ .set_master_width = .forward } },
    .{ .key = "decrease_master", .action = .{ .set_master_width = .reverse } },
    .{ .key = "increase_master_count", .action = .{ .set_master_count = .forward } },
    .{ .key = "decrease_master_count", .action = .{ .set_master_count = .reverse } },
    .{ .key = "stack_top", .action = .{ .grow_stack = .forward } },
    .{ .key = "stack_bottom", .action = .{ .grow_stack = .reverse } },
    .{ .key = "swap_master", .action = .{ .swap_master = .normal } },
    .{ .key = "swap_master_focus_swap", .action = .{ .swap_master = .focus_swap } },
    .{ .key = "cycle_layout_variants", .action = .{ .cycle_variants = .forward } },
    .{ .key = "cycle_layout_variants_reverse", .action = .{ .cycle_variants = .reverse } },
    .{ .key = "cycle_variants", .action = .{ .cycle_variants = .forward } },
    .{ .key = "focus_next_window", .action = .{ .cycle_focus = .forward } },
    .{ .key = "focus_prev_window", .action = .{ .cycle_focus = .reverse } },
    .{ .key = "scroll_view_left", .action = .{ .scroll_view = .reverse } },
    .{ .key = "scroll_view_right", .action = .{ .scroll_view = .forward } },
    .{ .key = "unminimize_lifo", .action = .{ .unminimize = .lifo } },
    .{ .key = "unminimize_fifo", .action = .{ .unminimize = .fifo } },
};

const action_map: std.StaticStringMap(types.Action) = blk: {
    @setEvalBranchQuota(10000);
    const info = @typeInfo(types.Action).@"union";
    var kvs: [info.field_names.len + action_entries.len]struct { []const u8, types.Action } = undefined;
    var n: usize = 0;
    for (info.field_names, info.field_types) |name, T| {
        if (T == void) {
            kvs[n] = .{ name, @field(types.Action, name) };
            n += 1;
        }
    }
    for (action_entries) |a| {
        for (kvs[0..n]) |kv| {
            if (std.mem.eql(u8, kv[0], a.key))
                @compileError("action key shadows a union tag name: " ++ a.key);
        }
        kvs[n] = .{ a.key, a.action };
        n += 1;
    }
    break :blk .initComptime(kvs[0..n]);
};

const workspace_action_specs = [_]struct { base: []const u8, make: *const fn (u8) types.Action }{
    .{ .base = "workspace", .make = workspaceSwitchTo },
    .{ .base = "move_to_workspace", .make = workspaceMoveTo },
    .{ .base = "toggle_tag", .make = workspaceToggleTag },
};

fn workspaceSwitchTo(ws: u8) types.Action {
    return .{ .switch_workspace = ws };
}
fn workspaceMoveTo(ws: u8) types.Action {
    return .{ .move_to_workspace = ws };
}
fn workspaceToggleTag(ws: u8) types.Action {
    return .{ .toggle_tag = ws };
}

pub const workspace_action_bases = std.StaticStringMap(void).initComptime(block: {
    var kvs: [workspace_action_specs.len]struct { []const u8, void } = undefined;
    for (workspace_action_specs, 0..) |spec, i| kvs[i] = .{ spec.base, {} };
    break :block kvs;
});

fn tryParseWorkspace(command: []const u8, prefix: []const u8) ?u8 {
    if (!std.mem.startsWith(u8, command, prefix)) return null;
    const num = std.fmt.parseInt(usize, command[prefix.len..], 10) catch return null;
    if (num < 1 or num > max_workspace_command_1based) return null;
    return @intCast(num - 1);
}

const action_verb_prefixes = [_][]const u8{
    "toggle_",
    "increase_",
    "decrease_",
    "grow_",
    "stack_",
    "swap_",
    "move_",
    "move_to_",
    "focus_",
    "close_",
    "kill_",
    "minimize_",
    "unminimize_",
    "cycle_",
    "scroll_",
    "workspace_",
    "all_",
    "dump_",
    "pin_",
};

fn looksLikeActionWord(cmd: []const u8) bool {
    if (cmd.len == 0) return false;
    for (cmd) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    for (action_verb_prefixes) |p| {
        if (std.mem.startsWith(u8, cmd, p)) return true;
    }
    return false;
}

fn hasPlaceholderFragment(cmd: []const u8) bool {
    if (std.mem.indexOf(u8, cmd, "{kill}") != null) return true;
    const lbrace = std.mem.indexOfScalar(u8, cmd, '{') orelse return false;
    return std.mem.indexOfScalarPos(u8, cmd, lbrace + 1, '}') != null;
}

pub fn parseAction(allocator: std.mem.Allocator, cmd: []const u8) !types.Action {
    if (action_map.get(cmd)) |a| return a;
    inline for (workspace_action_specs) |spec| {
        if (tryParseWorkspace(cmd, spec.base ++ "_")) |ws| return spec.make(ws);
    }
    if (std.mem.eql(u8, cmd, "auto_terminal")) {
        return .{ .exec = try resolveAutoTerminal(allocator) };
    }
    if (looksLikeActionWord(cmd))
        log.warn("Unrecognized action '{s}': running it as an exec command: " ++
            "check the spelling (action names are matched exactly)", .{cmd});
    if (hasPlaceholderFragment(cmd))
        log.warn("Action '{s}' still contains a '{{...}}' placeholder; executing it verbatim", .{cmd});
    return .{ .exec = try allocator.dupe(u8, cmd) };
}
