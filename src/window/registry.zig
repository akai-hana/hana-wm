//! Dispatch over the generated window module registry.

const std = @import("std");

const model = @import("model");
const contract = @import("window.contract");
const window_mods = @import("window_modules").modules;

/// Test seam counting `onWindowGone` fan-outs.
pub var onWindowGone_fires: usize = 0;

fn first(comptime field: std.meta.FieldEnum(contract.WindowModule)) ?*const contract.WindowModule {
    for (&window_mods) |*m| {
        if (@field(m.*, @tagName(field)) != null) return m;
    }
    return null;
}

/// Runs a hook on every module that binds it.
pub fn dispatchAll(comptime field: std.meta.FieldEnum(contract.WindowModule), args: anytype) void {
    if (comptime field == .onWindowGone) onWindowGone_fires += 1;
    for (&window_mods) |*m| {
        if (@field(m.*, @tagName(field))) |f| @call(.auto, f, args);
    }
}

/// Provider module for a first-match hook, or null when absent.
pub fn providerOf(comptime field: std.meta.FieldEnum(contract.WindowModule)) ?*const contract.WindowModule {
    return first(field);
}

/// Calls the first binder of a hook, if any.
pub fn callHook(comptime field: std.meta.FieldEnum(contract.WindowModule), args: anytype) void {
    const m = first(field) orelse return;
    @call(.auto, @field(m.*, @tagName(field)).?, args);
}

/// Calls the first binder and returns its bool, or false when absent.
pub fn callHookBool(comptime field: std.meta.FieldEnum(contract.WindowModule), args: anytype) bool {
    const m = first(field) orelse return false;
    return @call(.auto, @field(m.*, @tagName(field)).?, args);
}

/// Calls binders in order and returns the first true result.
pub fn dispatchFirstTrue(comptime field: std.meta.FieldEnum(contract.WindowModule), args: anytype) bool {
    for (&window_mods) |*m| {
        if (@field(m.*, @tagName(field))) |f| if (@call(.auto, f, args)) return true;
    }
    return false;
}

/// Replays a per-window ext blob: claimed module name first, then legacy
/// ordinal, then magic-byte scan across all modules.
pub fn deserializeWindowExt(
    claimed_name: ?[]const u8,
    legacy_ordinal: ?usize,
    win: u32,
    payload: []const u8,
    m: *model.Model,
) bool {
    if (claimed_name) |name| {
        for (window_mods) |mod| {
            if (!std.mem.eql(u8, mod.name, name)) continue;
            if (mod.deserializeWindow) |f| {
                if (f(win, payload, m)) return true;
            }
            break;
        }
    } else if (legacy_ordinal) |ordinal| {
        if (ordinal < window_mods.len) {
            if (window_mods[ordinal].deserializeWindow) |f| {
                if (f(win, payload, m)) return true;
            }
        }
    }
    for (window_mods) |mod| {
        if (mod.deserializeWindow) |f| {
            if (f(win, payload, m)) return true;
        }
    }
    return false;
}
